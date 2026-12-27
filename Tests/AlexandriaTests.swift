import XCTest
import ReadiumShared
import UIKit
@testable import Alexandria

final class AlexandriaTests: XCTestCase {
    func testLegacyAndOfflinePositions() throws {
        let legacy = #"{"position":{"locator":"tablet","progression":0.15,"stamp":{"wall":10,"counter":0,"device":"tablet"}}}"#
        var tablet = ReadingState()
        tablet.books["book"] = try JSONDecoder().decode(BookState.self, from: Data(legacy.utf8))
        var phone = ReadingState()
        var b = BookState()
        b.record(Position(locator:"phone", progression:0.25, stamp:Stamp(wall:20,counter:0,device:"phone")))
        phone.books["book"] = b
        var reverse = phone
        reverse.merge(tablet)
        tablet.merge(phone)
        XCTAssertEqual(reverse, tablet)
        XCTAssertEqual(tablet.books["book"]?.offer(for:"tablet")?.progression, 0.25)
        XCTAssertNil(tablet.books["book"]?.offer(for:"phone"))
        var reopened = try JSONDecoder().decode(ReadingState.self, from: JSONEncoder().encode(tablet))
        XCTAssertEqual(reopened.books["book"]?.positions["tablet"]?.progression, 0.15)
        XCTAssertEqual(reopened.books["book"]?.position?.stamp.device, "phone")
        reopened.books["book"]?.record(Position(locator:"earlier",progression:0.05,stamp:Stamp(wall:30,counter:0,device:"phone")))
        reopened.merge(tablet)
        XCTAssertEqual(reopened.books["book"]?.furthest?.progression, 0.25)
        XCTAssertEqual(reopened.books["book"]?.positions["phone"]?.progression, 0.05)
    }

    func testResetSurvivesStaleRowsAndRestart() throws {
        var book = BookState()
        book.record(Position(locator:"here", progression:0.15, stamp:Stamp(wall:1,counter:0,device:"tablet")))
        book.record(Position(locator:"ahead", progression:0.75, stamp:Stamp(wall:2,counter:0,device:"phone")))
        let stale = ReadingState(books:["book":book])
        let reset = Stamp(wall:3,counter:0,device:"tablet")
        book.resetFurthest(locator:"here", progression:0.15, stamp:reset)
        var state = try JSONDecoder().decode(ReadingState.self, from: JSONEncoder().encode(ReadingState(books:["book":book])))
        state.merge(stale)
        XCTAssertEqual(state.maxStamp, reset)
        XCTAssertEqual(state.books["book"], book)
        var reverse = stale
        reverse.merge(state)
        XCTAssertEqual(reverse, state)
        XCTAssertEqual(reverse.books["book"]?.positions, stale.books["book"]?.positions)
        XCTAssertEqual(reverse.books["book"]?.position, stale.books["book"]?.position)
        book.record(Position(locator:"new", progression:0.2, stamp:Stamp(wall:4,counter:0,device:"phone")))
        book.record(Position(locator:"back", progression:0.1, stamp:Stamp(wall:5,counter:0,device:"phone")))
        state.merge(ReadingState(books:["book":book]))
        XCTAssertEqual(state.books["book"]?.furthest?.progression, 0.2)
    }

    func fixtureIdentity() throws -> Identity { try Identity(String(repeating:"0",count:63)+"1") }
    func testEnvelopeAuthenticationEncryptionAndAndroidShape() throws {
        let identity = try fixtureIdentity()
        var state = ReadingState()
        var book = BookState()
        book.record(Position(locator:"{\"href\":\"chapter.xhtml\",\"type\":\"application/xhtml+xml\",\"locations\":{\"progression\":0.4}}",progression:0.4,stamp:Stamp(wall:1234,counter:0,device:"swift")))
        state.books[String(repeating:"a",count:64)] = book
        let event = try Envelope.seal(state,identity:identity)
        XCTAssertEqual(event.kind,30078); XCTAssertTrue(Identity.verify(event))
        XCTAssertFalse(event.content.contains("chapter.xhtml"))
        XCTAssertEqual(try Envelope.open(event,identity:identity),state)
        let wrong = try Identity(String(repeating:"0",count:63)+"2")
        XCTAssertThrowsError(try Envelope.open(event,identity:wrong))
        let tampered = NostrEvent(id:event.id,pubkey:event.pubkey,created_at:event.created_at,kind:event.kind,tags:event.tags,content:event.content+" ",sig:event.sig)
        XCTAssertThrowsError(try Envelope.open(tampered,identity:identity))
        let content = try JSONDecoder().decode(Envelope.Content.self,from:Data(event.content.utf8))
        let packed = try NIP44.decrypt(content.chunks[0],key:identity.conversationKey())
        let json = try gzip(XCTUnwrap(Data(base64Encoded:packed)),decompress:true)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:json) as? [String:Any])
        XCTAssertEqual(object["schema"] as? String,"org.wingman.alexandria.state")
    }
    func testChunkingAndNIP44Tamper() throws {
        let identity = try fixtureIdentity(); let key = try identity.conversationKey()
        let encrypted = try NIP44.encrypt(Data("private passage".utf8),key:key)
        var bytes = try XCTUnwrap(Data(base64Encoded:encrypted)); bytes[40] ^= 1
        XCTAssertThrowsError(try NIP44.decrypt(bytes.base64EncodedString(),key:key))
        XCTAssertEqual(try NIP44.decrypt(encrypted,key:key),Data("private passage".utf8))
    }
    func testMergeConvergesAndDeletionWins() {
        let s = Stamp(wall:10,counter:0,device:"a")
        let live = Annotation(id:"n",locator:"{}",text:"secret",label:"",createdAt:10,deleted:false,stamp:s)
        var dead = live; dead.deleted = true; dead.text = ""
        var x = ReadingState(); var bx = BookState(); bx.notes["n"] = live; x.books["hash"] = bx
        var y = ReadingState(); var by = BookState(); by.notes["n"] = dead; y.books["hash"] = by
        var xy = x; xy.merge(y); var yx = y; yx.merge(x)
        XCTAssertEqual(xy,yx); XCTAssertTrue(xy.books["hash"]!.notes["n"]!.deleted)
        var twice = xy; twice.merge(xy); XCTAssertEqual(twice,xy)
    }
    func testTransportRefusesUnsafeOrigins() throws {
        let id = try fixtureIdentity()
        for origin in ["http://tower.example","https://name:password@tower.example","https://tower.example/api","https://tower.example?x=1"] { XCTAssertThrowsError(try Tower(origin:origin,identity:id)) }
        XCTAssertEqual(try Tower(origin:"https://tower.example/",identity:id).origin.absoluteString,"https://tower.example")
    }
    @MainActor func testImportReadPersistAnnotationsAndResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = LibraryModel(directory:root)
        let fixture = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
        let book = try await model.importBook(fixture)
        XCTAssertEqual(model.disk.books.count,1)
        _ = try await model.importBook(fixture); XCTAssertEqual(model.disk.books.count,1)
        let publication = try await model.open(model.file(book))
        XCTAssertFalse(publication.readingOrder.isEmpty)
        let reader = try ReaderController(publication:publication,book:book,model:model)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene:scene); window.rootViewController = reader; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var rendered = ""
        for _ in 0..<30 {
            try await Task.sleep(for:.milliseconds(300))
            if case .success(let value) = await reader.navigator.evaluateJavaScript("document.body.innerText") { rendered = value as? String ?? "" }
            if rendered.count > 30 && reader.navigator.currentLocation != nil { break }
        }
        XCTAssertGreaterThan(rendered.count,30,"Readium must render real EPUB text")
        let start = try XCTUnwrap(reader.navigator.currentLocation)
        XCTAssertNil(model.disk.reading.books[book.id]?.position, "Opening alone must not advance the clock")
        let font = try await reader.navigator.evaluateJavaScript("parseFloat(getComputedStyle(document.body).fontSize)").get()
        XCTAssertLessThan((font as? NSNumber)?.doubleValue ?? 1000,60,"Readium uses a multiplier, not percentage units")
        let image = UIGraphicsImageRenderer(bounds:reader.view.bounds).image { _ in reader.view.drawHierarchy(in:reader.view.bounds,afterScreenUpdates:true) }
        let attachment = XCTAttachment(image:image); attachment.name = "Offline Readium EPUB"; attachment.lifetime = .keepAlways; add(attachment)

        reader.navigating = true
        let jumped = await reader.navigator.go(to: publication.readingOrder[2])
        XCTAssertTrue(jumped)
        let returned = await reader.navigator.go(to: start)
        XCTAssertTrue(returned)
        XCTAssertEqual(reader.navigator.currentLocation?.href, start.href)

        let locator = Locator(href:AnyURL(string:publication.readingOrder[0].href)!,mediaType:.xhtml,locations:.init(progression:0.3,totalProgression:0.2))
        model.position(book,locator:locator)
        model.annotate(book,kind:"bookmarks",locator:locator)
        model.annotate(book,kind:"notes",locator:locator,text:"A test note")
        model.annotate(book,kind:"highlights",locator:locator,text:"An offline passage")
        let reloaded = LibraryModel(directory:root)
        XCTAssertEqual(reloaded.disk.books,[book]); XCTAssertEqual(reloaded.disk.reading,model.disk.reading)
        XCTAssertEqual(reloaded.disk.reading.books[book.id]?.position?.progression,0.2)
        let before = try XCTUnwrap(reloaded.disk.reading.books[book.id])
        let android = try XCTUnwrap(locatorFrom(#"{"href":"OEBPS\/chapter.xhtml","type":"application\/xhtml+xml","locations":{"progression":0,"totalProgression":0.09}}"#))
        reloaded.resetFurthest(book, locator: android)
        let restored = try XCTUnwrap(LibraryModel(directory:root).disk.reading.books[book.id])
        XCTAssertEqual(restored.furthest?.progression, 0.09)
        XCTAssertEqual(restored.furthest?.furthestReset, restored.furthest?.stamp)
        XCTAssertEqual(restored.positions, before.positions)
        XCTAssertEqual(restored.position, before.position)
        let note = try XCTUnwrap(reloaded.disk.reading.books[book.id]?.notes.values.first)
        reloaded.annotate(book,kind:"notes",locator:locator,text:"Edited",existing:note)
        XCTAssertEqual(reloaded.disk.reading.books[book.id]?.notes[note.id]?.text,"Edited")
        reloaded.annotate(book,kind:"notes",locator:locator,existing:note,deleted:true)
        XCTAssertEqual(reloaded.disk.reading.books[book.id]?.notes[note.id]?.text,"")
        XCTAssertTrue(reloaded.disk.reading.books[book.id]?.notes[note.id]?.deleted == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath:reloaded.file(book).path))
    }
}

extension AlexandriaTests {
    @MainActor func testPickerBatchAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LibraryModel(directory:root)
        let fixture = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
        let invalid = root.appendingPathComponent("broken.epub")
        try Data("invalid".utf8).write(to:invalid)
        model.busy = true
        model.receiveEPUBs(.success([fixture]))
        XCTAssertNotNil(model.error)
        model.error = nil
        model.busy = false
        model.receiveEPUBs(.success([]))
        XCTAssertTrue(model.importReport?.contains("no files") == true)
        model.receiveEPUBs(.failure(CocoaError(.userCancelled)))
        XCTAssertEqual(model.importReport,"The picker closed without returning files.")
        model.receiveEPUBs(.failure(CocoaError(.fileReadNoPermission)))
        XCTAssertTrue(model.importReport?.contains("Could not open selection") == true)
        #if targetEnvironment(macCatalyst)
        XCTAssertFalse(model.receiveDroppedEPUBs([fixture, URL(string:"https://example.org/book.epub")!]))
        XCTAssertFalse(model.receiveDroppedEPUBs([root]))
        XCTAssertTrue(model.receiveDroppedEPUBs([invalid,fixture,fixture]))
        #else
        model.receiveEPUBs(.success([invalid,fixture,fixture]))
        #endif
        #if targetEnvironment(macCatalyst)
        XCTAssertEqual(model.importReport,"Opening EPUB selection…")
        #endif
        for _ in 0..<200 where model.busy { try await Task.sleep(for:.milliseconds(50)) }
        let report = try XCTUnwrap(model.importReport)
        XCTAssertTrue(report.contains("Could not import broken.epub"),report)
        XCTAssertTrue(report.contains("Added"),report)
        XCTAssertTrue(report.contains("Already in library"),report)
        XCTAssertTrue(model.transfers.isEmpty)
        XCTAssertThrowsError(try model.enqueueUpload(XCTUnwrap(model.disk.books.first)))
        XCTAssertTrue(model.transfers.isEmpty)
        let restored = LibraryModel(directory:root)
        XCTAssertEqual(restored.disk.books.count,1)
        let book = try XCTUnwrap(restored.disk.books.first)
        let publication = try await restored.open(restored.file(book))
        XCTAssertFalse(publication.readingOrder.isEmpty)
    }
}

#if targetEnvironment(macCatalyst)
import SwiftUI

extension AlexandriaTests {
    @MainActor func testDesktopLibraryLayouts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let model = LibraryModel(directory:directory)
        let titles = ["The Night Garden", "Sea of Glass", "Notes from a Small Observatory", "Coastlines", "The Orchard", "Fieldwork", "North"]
        for (index,title) in titles.enumerated() {
            let id = String(index)
            model.disk.books.append(Book(id:id,title:title,authors:["Sample Author"]))
        }
        let position = Position(locator:"fixture",progression:0.31,stamp:Stamp(wall:1,counter:0,device:model.disk.device))
        var state = BookState()
        state.record(position)
        model.disk.reading.books["0"] = state
        for width in [CGFloat(720),1440] {
            let bounds = CGRect(x:0,y:0,width:width,height:960)
            let host = UIHostingController(rootView:RootView(model:model).preferredColorScheme(.dark))
            host.view.frame = bounds
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds:300_000_000)
            let image = UIGraphicsImageRenderer(bounds:bounds).image { _ in
                host.view.drawHierarchy(in:bounds,afterScreenUpdates:true)
            }
            let attachment = XCTAttachment(image:image)
            attachment.name = "Library-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
#endif

#if targetEnvironment(macCatalyst)
extension AlexandriaTests {
    @MainActor func testPickerCallbackOrdering() async throws {
        let picker = EPUBPicker()
        let fixture = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
        var results = [Result<[URL],Error>]()
        let trace = Trace()
        var emptyResult: [URL]?
        let empty = picker.begin(trace: trace) { emptyResult = try? $0.get() }
        picker.documentPicker(empty, didPickDocumentsAt: [])
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(emptyResult, [])
        let lines = try DiagnosticLog.shared.report().split(separator: "\n")
        XCTAssertTrue(lines.contains { $0.contains(trace.id.uuidString) && $0.contains("empty") })
        let first = picker.begin { results.append($0) }
        picker.documentPickerWasCancelled(first)
        picker.documentPicker(first,didPickDocumentsAt:[fixture])
        picker.documentPickerWasCancelled(first)
        let second = picker.begin { results.append($0) }
        picker.documentPicker(first,didPickDocumentsAt:[fixture])
        picker.documentPicker(second,didPickDocumentsAt:[fixture])
        picker.documentPickerWasCancelled(second)
        let cancelled = picker.begin { results.append($0) }
        picker.documentPickerWasCancelled(cancelled)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(results.count,3)
        guard results.count == 3 else { return }
        XCTAssertEqual(try results[0].get(),[fixture])
        XCTAssertEqual(try results[1].get(),[fixture])
        XCTAssertThrowsError(try results[2].get()) { XCTAssertEqual(($0 as? CocoaError)?.code,.userCancelled) }
    }

    @MainActor func testPickerSeparateSelections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = LibraryModel(directory:root)
        let picker = EPUBPicker()
        let fixture = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
        let copy = root.appendingPathComponent("renamed.epub")
        try FileManager.default.copyItem(at:fixture,to:copy)
        for (url, expected) in [(fixture,"Added"),(copy,"Already in library")] {
            let panel = picker.begin { model.receiveEPUBs($0) }
            picker.documentPicker(panel,didPickDocumentsAt:[url])
            picker.documentPickerWasCancelled(panel)
            for _ in 0..<200 where model.busy { try await Task.sleep(for:.milliseconds(50)) }
            XCTAssertTrue(model.importReport?.contains(expected) == true,model.importReport ?? "")
            XCTAssertTrue(model.transfers.isEmpty)
        }
        let panel = picker.begin { model.receiveEPUBs($0) }
        picker.documentPickerWasCancelled(panel)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(model.importReport,"The picker closed without returning files.")
        try FileManager.default.removeItem(at:copy)
        let reopened = LibraryModel(directory:root)
        XCTAssertEqual(reopened.disk.books.count,1)
        let saved = try XCTUnwrap(reopened.disk.books.first)
        let publication = try await reopened.open(reopened.file(saved))
        XCTAssertFalse(publication.readingOrder.isEmpty)
        XCTAssertTrue(reopened.transfers.isEmpty)
    }
}
#endif

extension AlexandriaTests {
    func testPickerDiagnosticExport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = DiagnosticLog(directory: root, limit: 512)
        let first = Trace()
        log.append(first, .tap)
        let next = Trace()
        for _ in 0..<20 { log.append(next, .response, 403) }
        let report = try DiagnosticLog(directory: root, limit: 512).report()
        XCTAssertFalse(report.contains(first.id.uuidString))
        XCTAssertTrue(report.contains(next.id.uuidString))
        XCTAssertTrue(report.contains("403"))
        XCTAssertLessThanOrEqual(report.utf8.count, 1024)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
        let dirty = report.replacingOccurrences(of: "{", with: #"{"url":"https://private/book.epub","credential":"secret","#)
        try Data(dirty.utf8).write(to: root.appendingPathComponent("events.jsonl"))
        log.append(next, .failed, 1234567)
        let exported = try log.report()
        XCTAssertTrue(exported.contains("failed"))
        XCTAssertFalse(exported.contains("private"))
        XCTAssertFalse(exported.contains("secret"))
        XCTAssertFalse(exported.contains("1234567"))
        #if targetEnvironment(macCatalyst)
        let destination = root.appendingPathComponent("report.txt")
        let wrapper = DiagnosticsScreen.TextFile(text: exported).exportWrapper()
        try wrapper.write(to: destination, options: .atomic, originalContentsURL: nil)
        XCTAssertEqual(try Data(contentsOf: destination), Data(exported.utf8))
        try FileManager.default.removeItem(at: destination)
        #endif
        try log.clear()
        XCTAssertEqual(try log.report(), "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}
