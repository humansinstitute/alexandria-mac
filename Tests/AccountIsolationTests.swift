import XCTest
@testable import Alexandria

@MainActor final class AccountIsolationTests: XCTestCase {
    func testSwitchPreservesSeparateLibrariesAndKeychainRecovery() throws {
        let old = try Identity.load()
        let first = try Identity.create(); let second = try Identity.create()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at:directory)
            try? KeyStore.delete(account:"identity.\(first.publicKey)")
            try? KeyStore.delete(account:"identity.\(second.publicKey)")
            if let old { try? old.save() } else { try? KeyStore.delete(account:"identity") }
        }
        try KeyStore.delete(account:"identity")
        let model = LibraryModel(directory:directory)
        model.disk.books = [Book(id:String(repeating:"a",count:64),title:"Original offline book",authors:[])]
        model.save()
        try model.signIn(first.backupSecret())
        XCTAssertEqual(model.disk.books.count,1)
        let legacy = model.directory
        try model.signIn(second.backupSecret())
        XCTAssertTrue(model.disk.books.isEmpty)
        XCTAssertNotEqual(model.directory,legacy)
        model.disk.books = [Book(id:String(repeating:"b",count:64),title:"Second private book",authors:[])]; model.save()
        try model.switchAccount(first.publicKey)
        XCTAssertEqual(model.disk.books.map(\.title),["Original offline book"])
        let reopened = LibraryModel(directory:directory)
        XCTAssertEqual(reopened.identity?.publicKey,first.publicKey)
        XCTAssertEqual(reopened.disk.books.map(\.title),["Original offline book"])
        try reopened.switchAccount(second.publicKey)
        XCTAssertEqual(reopened.disk.books.map(\.title),["Second private book"])
    }
    func testCorruptLibraryIsNotOverwritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:directory) }
        let file = directory.appendingPathComponent("library.json")
        let corrupt = Data("preserve recovery evidence".utf8); try corrupt.write(to:file)
        let model = LibraryModel(directory:directory); model.save()
        XCTAssertNotNil(model.error)
        XCTAssertEqual(try Data(contentsOf:file),corrupt)
        XCTAssertThrowsError(try model.createIdentity())
    }
    func testDisconnectRestoresOfflineStateAndRetainsWorkspaceReplica() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let model = LibraryModel(directory:directory)
        let hash = String(repeating:"a",count:64)
        let book = Book(id:hash,title:"Retained download",authors:[])
        model.disk.books = [book]
        let offline = Position(locator:"offline-private",progression:0.1,stamp:Stamp(wall:1,counter:0,device:"fixture"))
        let connected = Position(locator:"workspace-private",progression:0.8,stamp:Stamp(wall:2,counter:0,device:"fixture"))
        var state = BookState(); state.position = offline; model.disk.reading.books[hash] = state
        let workspace = Workspace(id:UUID().uuidString,app:alexandriaApp,label:"Isolated")
        model.switchReadingScope(origin:"https://fixture.invalid",workspace:workspace)
        model.disk.origin = "https://fixture.invalid"; model.disk.workspace = workspace
        XCTAssertTrue(model.disk.reading.books.isEmpty)
        state.position = connected; model.disk.reading.books[hash] = state
        let oldContext = model.contextID
        try model.disconnect()
        XCTAssertEqual(model.disk.books,[book]); XCTAssertEqual(model.disk.reading.books[hash]?.position,offline)
        XCTAssertThrowsError(try model.requireContext(oldContext))
        model.switchReadingScope(origin:"https://fixture.invalid",workspace:workspace)
        XCTAssertEqual(model.disk.reading.books[hash]?.position,connected)
    }

}
