import XCTest
@testable import Alexandria

final class TransferQueueTests: XCTestCase {
  func testDismissalOnlyHidesCurrentNotice() {
    var visibility = NoticeVisibility()
    XCTAssertTrue(visibility.shows("job1Queued"))
    visibility.dismiss("job1Queued")
    XCTAssertFalse(visibility.shows("job1Queued"))
    XCTAssertTrue(visibility.shows("job1Failed"))
    XCTAssertTrue(visibility.shows("job2Queued"))
  }
  @MainActor func testDedupeRelaunchCheckpointAndExplicitCancelledReplacement() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    let identity = try Identity.create()
    let model = LibraryModel(directory:directory); model.identity = identity
    let workspace = Workspace(id:UUID().uuidString,app:identity.npub,label:"Queue fixture")
    model.disk.workspace = workspace; model.disk.origin = "https://fixture.invalid"
    // Block execution without using any network; this test exercises durable scheduling.
    model.transferTask = Task {}; defer { model.transferTask?.cancel(); model.transferTask = nil }
    let book = Book(id:String(repeating:"a",count:64),title:"Offline fixture",authors:[])
    try model.enqueueUpload(book); try model.enqueueUpload(book)
    XCTAssertEqual(model.transfers.count,1)
    let id = try XCTUnwrap(model.transfers.first?.id)
    model.transfers[0].state = "Transferring"; model.transfers[0].fraction = 0.5
    model.transfers[0].preparedObject = "11111111-1111-4111-8111-111111111111"; model.transfers[0].preparedURL = "https://fixture.invalid/api/v4/storage/11111111-1111-4111-8111-111111111111"
    model.saveTransfers()
    let restored = LibraryModel(directory:directory)
    XCTAssertEqual(restored.transfers.first?.state,"Interrupted — retry required")
    XCTAssertEqual(restored.transfers.first?.fraction,0)
    XCTAssertEqual(restored.transfers.first?.preparedObject,model.transfers.first?.preparedObject)
    XCTAssertEqual(restored.transfers.first?.preparedURL,model.transfers.first?.preparedURL)
    XCTAssertNil(restored.transferTask,"Relaunch must not pretend background delivery resumed")
    model.disk.books = [book]
    try model.editMetadata(book,title:"Edited",authors:"One; Two")
    let edited = try XCTUnwrap(LibraryModel(directory:directory).disk.books.first)
    XCTAssertEqual(edited.authors,["One","Two"])
    model.transfers[0].state = "Failed"
    model.transfers[0].error = "Offline"
    try model.enqueueUploads([edited,edited])
    XCTAssertEqual(model.transfers.count,1)
    XCTAssertEqual(model.transfers[0].state,"Queued")
    XCTAssertEqual(model.transfers[0].fraction,0)
    XCTAssertNil(model.transfers[0].error)
    XCTAssertEqual(model.transfers[0].title,"Edited")
    XCTAssertEqual(LibraryModel(directory:directory).transfers.first?.preparedObject,restored.transfers.first?.preparedObject)
    model.transfers[0].state = "Complete"
    try model.enqueueUpload(edited)
    XCTAssertEqual(model.transfers[0].state,"Queued")
    model.cancelTransfer(id); XCTAssertEqual(model.transfers.first?.state,"Cancelled")
    try model.enqueueUpload(book); XCTAssertEqual(model.transfers.count,2)
    let persisted = try JSONDecoder().decode([LibraryTransfer].self,from:Data(contentsOf:model.transferFile))
    XCTAssertEqual(persisted.first?.state,"Cancelled"); XCTAssertEqual(persisted.last?.state,"Queued")
  }
  @MainActor func testCorruptQueueIsPreservedAndCannotBeOverwrittenByNewJob() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    let file = directory.appendingPathComponent("transfers.json"), corrupt = Data("{interrupted invalid JSON".utf8)
    try corrupt.write(to:file)
    let model = LibraryModel(directory:directory); model.identity = try Identity.create()
    model.disk.workspace = Workspace(id:UUID().uuidString,app:model.identity!.npub,label:"Fixture")
    XCTAssertTrue(model.transferLoadFailure)
    XCTAssertThrowsError(try model.enqueueUpload(Book(id:String(repeating:"a",count:64),title:"Fixture",authors:[])))
    model.saveTransfers(); XCTAssertEqual(try Data(contentsOf:file),corrupt)
  }
  @MainActor func testDownloadDedupeAndAlreadyInstalledBookAvoidsJob() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    let model = LibraryModel(directory:directory); model.identity = try Identity.create(); model.disk.workspace = Workspace(id:UUID().uuidString,app:model.identity!.npub,label:"Fixture"); model.disk.origin = "https://fixture.invalid"
    model.transferTask = Task {}; defer { model.transferTask?.cancel(); model.transferTask = nil }
    let remote = RemoteBook(id:String(repeating:"b",count:64),object:UUID().uuidString,size:200,title:"Fixture",authors:[])
    try model.enqueueDownload(remote); try model.enqueueDownload(remote); XCTAssertEqual(model.transfers.count,1)
    let installed = RemoteBook(id:String(repeating:"c",count:64),object:UUID().uuidString,size:100,title:"Installed",authors:[])
    model.disk.books.append(.init(id:installed.id,title:installed.title,authors:[]))
    try model.enqueueDownload(installed); XCTAssertEqual(model.transfers.count,1)
  }
  func testCancellationAfterPreparedCheckpointNeverCompletesOrRegistersCatalog() async throws {
    let identity = try Identity.create(); var tower = try Tower(origin:"https://fixture.invalid",identity:identity)
    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]; tower.transport = URLSession(configuration:config)
    defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let object = UUID().uuidString; var paths: [String] = []
    FixtureProtocol.handler = { request in
      if request.url!.path.hasSuffix("/rows") { return (200,Data(#"{"rows":[]}"#.utf8)) }
      paths.append(request.url!.path)
      XCTAssertTrue(request.url!.path.hasSuffix("/storage/prepare"))
      return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"upload_url":"https://fixture.invalid/api/v4/storage/"+object,"is_public":false]))
    }
    let bytes = Data("fixture".utf8)
    do {
      try await tower.upload(bytes,hash:SHA256Hex.of(bytes),title:"Fixture",authors:[],workspace:.init(id:UUID().uuidString,app:identity.npub,label:"Fixture"),onPrepared:{ prepared,_ in XCTAssertEqual(prepared,object); throw CancellationError() })
      XCTFail("Upload ignored cancellation")
    } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    XCTAssertEqual(paths.count,1); XCTAssertFalse(paths.contains(where:{$0.hasSuffix("/complete") || $0.contains("/db/")}))
  }
  func testResumeCheckpointReusesObjectAndVerifiesBeforeRegisteringCatalog() async throws {
    let identity = try Identity.create(); var tower = try Tower(origin:"https://fixture.invalid",identity:identity)
    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]; tower.transport = URLSession(configuration:config)
    defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let object = UUID().uuidString, bytes = Data("fixture".utf8); let hash = SHA256Hex.of(bytes); var paths: [String] = []
    FixtureProtocol.handler = { request in
      let path = request.url!.path; paths.append(path)
      XCTAssertFalse(path.hasSuffix("/prepare"),"Checkpoint must not allocate a second object")
      if request.httpMethod == "GET" && path.contains("/db/") {
        let row: [String:Any] = ["owner_npub":identity.npub,"visibility":"private","row_id":identity.publicKey+"."+hash,
                                "data":["sha256":hash,"size_bytes":String(bytes.count),"storage_object_id":object]]
        return (200,try JSONSerialization.data(withJSONObject:["rows":paths.count > 2 ? [row] : []]))
      }
      if path.contains("/db/") { XCTAssertTrue(paths.contains("/api/v4/storage/" + object)); return (200,Data("{}".utf8)) }
      return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"sha256_hex":hash,"size_bytes":String(bytes.count),"completed_at":"2026-11-29"]))
    }
    try await tower.upload(bytes,hash:hash,title:"Fixture",authors:[],workspace:.init(id:UUID().uuidString,app:identity.npub,label:"Fixture"),checkpoint:(object,"https://fixture.invalid/api/v4/storage/"+object))
    XCTAssertEqual(paths.count,4); XCTAssertTrue(paths.last!.contains("/db/")); XCTAssertFalse(paths.contains(where:{$0.hasSuffix("/complete")}))
  }
  @MainActor func testSemanticallyMalformedPersistedDownloadsArePreservedWithoutScheduling() throws {
    let identity = try Identity.create(), workspace = Workspace(id:UUID().uuidString,app:"fixture-app",label:"Fixture")
    let valid = LibraryTransfer(direction:"Download",bookID:String(repeating:"a",count:64),title:"Fixture",object:UUID().uuidString,size:100,workspace:workspace,origin:"https://fixture.invalid")
    let encoded = try JSONEncoder().encode([valid])
    let original = try XCTUnwrap(JSONSerialization.jsonObject(with:encoded) as? [[String:Any]])
    for fault in ["missingObject","missingSize","invalidHash","insecureOrigin","invalidFileID","partialCheckpoint","fraction"] {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at:directory) }
      try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
      var bad = original
      switch fault {
      case "missingObject": bad[0].removeValue(forKey:"object")
      case "missingSize": bad[0].removeValue(forKey:"size")
      case "invalidHash": bad[0]["bookID"] = "not-a-hash"
      case "insecureOrigin": bad[0]["origin"] = "http://fixture.invalid"
      case "invalidFileID": bad[0]["remoteFileID"] = "not-a-uuid"
      case "partialCheckpoint": bad[0]["preparedObject"] = UUID().uuidString
      default: bad[0]["fraction"] = 2.0
      }
      let corrupted = try JSONSerialization.data(withJSONObject:bad), file = directory.appendingPathComponent("transfers.json")
      try corrupted.write(to:file)
      let model = LibraryModel(directory:directory); model.identity = identity
      XCTAssertTrue(model.transferLoadFailure,fault); XCTAssertTrue(model.transfers.isEmpty,fault); XCTAssertNil(model.transferTask,fault)
      model.saveTransfers(); XCTAssertEqual(try Data(contentsOf:file),corrupted,fault)
    }
  }

  func testExpiredPresignedCheckpointFailsWithoutCompletingOrRegisteringOrPreparing() async throws {
    let identity = try Identity.create(); var tower = try Tower(origin:"https://fixture.invalid",identity:identity)
    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]; tower.transport = URLSession(configuration:config)
    defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let object = UUID().uuidString, bytes = Data("fixture".utf8); var paths: [String] = []
    FixtureProtocol.handler = { request in
      if request.url!.path.hasSuffix("/rows") { return (200,Data(#"{"rows":[]}"#.utf8)) }
      paths.append(request.url!.path)
      if request.httpMethod == "PUT" {
        XCTAssertEqual(request.url!.host,"object.fixture.invalid")
        XCTAssertNil(request.value(forHTTPHeaderField:"Authorization"),"Presigned object URL must never receive Nostr auth")
        return (403,Data("<Error><Code>ExpiredToken</Code><Message>The provided token has expired</Message></Error>".utf8))
      }
      XCTAssertEqual(request.url!.path,"/api/v4/storage/" + object)
      return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"completed_at":NSNull()]))
    }
    do {
      try await tower.upload(bytes,hash:SHA256Hex.of(bytes),title:"Fixture",authors:[],workspace:.init(id:UUID().uuidString,app:identity.npub,label:"Fixture"),checkpoint:(object,"https://object.fixture.invalid/expired-upload"))
      XCTFail("Expired upload was accepted")
    } catch is ExpiredUploadURL {} catch { XCTFail("Unexpected error \(error)") }
    XCTAssertEqual(paths,["/api/v4/storage/" + object,"/expired-upload"])
    XCTAssertFalse(paths.contains(where:{$0.hasSuffix("/complete") || $0.hasSuffix("/prepare") || $0.contains("/db/")}))
  }

  func testGenericPresignedDenialRetainsCheckpointAndNeverCompletesOrPrepares() async throws {
    let identity = try Identity.create(); var tower = try Tower(origin:"https://fixture.invalid",identity:identity)
    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]; tower.transport = URLSession(configuration:config)
    defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let object = UUID().uuidString, bytes = Data("fixture".utf8); var paths: [String] = []
    FixtureProtocol.handler = { request in
      if request.url!.path.hasSuffix("/rows") { return (200,Data(#"{"rows":[]}"#.utf8)) }
      paths.append(request.url!.path)
      if request.httpMethod == "PUT" { return (403,Data("<Error><Code>AccessDenied</Code><Message>Access Denied</Message></Error>".utf8)) }
      return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"completed_at":NSNull()]))
    }
    var retained: (String,String)?
    do {
      try await tower.upload(bytes,hash:SHA256Hex.of(bytes),title:"Fixture",authors:[],workspace:.init(id:UUID().uuidString,app:identity.npub,label:"Fixture"),checkpoint:(object,"https://object.fixture.invalid/denied"),onPrepared:{ retained = ($0,$1) })
      XCTFail("Denied upload was accepted")
    } catch is ExpiredUploadURL { XCTFail("Generic AccessDenied must not invalidate the checkpoint or allocate a replacement") } catch {}
    XCTAssertEqual(retained?.0,object); XCTAssertEqual(retained?.1,"https://object.fixture.invalid/denied")
    XCTAssertEqual(paths,["/api/v4/storage/"+object,"/denied"])
  }
  func testExpiryClassificationRequiresBoundedStructuredProviderProof() {
    XCTAssertTrue(UploadExpiry.confirmed(status:403,body:Data("{\"code\":\"ExpiredToken\"}".utf8)))
    XCTAssertTrue(UploadExpiry.confirmed(status:400,body:Data("<Error><Code>AccessDenied</Code><Message>Request has expired</Message></Error>".utf8)))
    for body in ["ExpiredToken","{\"code\":\"AccessDenied\"}","<html>Request has expired</html>","<Error><Code>MalformedRequest</Code></Error>",String(repeating:"x",count:65537)] { XCTAssertFalse(UploadExpiry.confirmed(status:403,body:Data(body.utf8))) }
    XCTAssertFalse(UploadExpiry.confirmed(status:500,body:Data("{\"code\":\"ExpiredToken\"}".utf8)))
  }

}

extension TransferQueueTests {
    @MainActor func testFolderToFailedUploadAndCatalogRetry() async throws {
        try await verifyCatalogRetry(usingFolder:true)
    }

    #if targetEnvironment(macCatalyst)
    @MainActor func testPickerRetriesLocalDuplicateAndReadsPrivateCatalog() async throws {
        try await verifyCatalogRetry(usingFolder:false)
    }
    #endif

    @MainActor private func verifyCatalogRetry(usingFolder: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = LibraryModel(directory:root)
        let folder = root.appendingPathComponent("Incoming")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let sample = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
        try FileManager.default.copyItem(at:sample,to:folder.appendingPathComponent("a.epub"))
        try Data("broken".utf8).write(to:folder.appendingPathComponent("b.epub"))
        try await model.importFolder(folder)
        XCTAssertTrue(model.importReport?.contains("failed 1") == true)
        let book = try XCTUnwrap(model.disk.books.first)
        model.disk.books.append(Book(id:String(repeating:"a",count:64),title:"Unrelated",authors:[]))
        let size = try Data(contentsOf:model.file(book)).count
        let identity = try Identity.create()
        model.identity = identity
        model.disk.workspace = Workspace(id:UUID().uuidString,app:identity.npub,label:"Fixture")
        model.disk.origin = "https://fixture.invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        model.transferSession = URLSession(configuration:config)
        defer { model.transferSession.invalidateAndCancel(); FixtureProtocol.handler = nil }
        let object = UUID().uuidString
        FixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("/rows") { return (200,Data(#"{"rows":[]}"#.utf8)) }
            if request.url!.path.hasSuffix("/prepare") {
                return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"upload_url":"https://fixture.invalid/api/v4/storage/"+object]))
            }
            return (503,Data())
        }
        #if targetEnvironment(macCatalyst)
        model.remote = [RemoteBook(id:book.id,object:object,size:size,title:book.title,authors:[])]
        let next = Workspace(id:UUID().uuidString,app:identity.npub,label:"Empty workspace")
        model.switchReadingScope(origin:model.disk.origin,workspace:next)
        model.disk.workspace = next
        XCTAssertTrue(model.importReport?.contains("Saved locally") == true)
        model.receiveEPUBs(.success([sample]),selection:UUID())
        XCTAssertTrue(model.importReport?.contains("Library changed") == true)
        XCTAssertFalse(model.busy)
        // No successful catalog refresh before the first drop.
        XCTAssertTrue(model.remote.isEmpty)
        XCTAssertFalse(model.receiveDroppedEPUBs([sample,folder]))
        model.busy = true
        XCTAssertFalse(model.receiveDroppedEPUBs([sample]))
        model.busy = false
        XCTAssertTrue(model.transfers.isEmpty)
        XCTAssertTrue(model.receiveDroppedEPUBs([sample,sample]))
        for _ in 0..<200 where model.busy { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertEqual(model.transfers.count,1)
        XCTAssertEqual(model.transfers.first?.bookID,book.id)
        #else
        try model.enqueueUpload(book)
        #endif
        await model.transferTask?.value
        XCTAssertEqual(model.transfers.first?.state,"Failed")
        XCTAssertTrue(model.uploadNotice?.contains("failed") == true)
        var rows = [[String:Any]]()
        var visible = false
        let winner = usingFolder ? UUID().uuidString : object
        FixtureProtocol.handler = { request in
            XCTAssertFalse(request.url!.path.hasSuffix("/prepare"))
            if request.httpMethod == "GET" && request.url!.path.hasSuffix("/alexandria.books/rows") {
                XCTAssertTrue(request.url!.query!.contains("visibility=private"))
                return (200,try JSONSerialization.data(withJSONObject:["rows":visible ? rows : []]))
            }
            if request.httpMethod == "POST" {
                XCTAssertTrue(request.url!.path.hasSuffix("/alexandria.books/rows"))
                let stream = request.httpBodyStream ?? InputStream(data:request.httpBody ?? Data())
                stream.open()
                defer { stream.close() }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with:stream) as? [String:Any])
                var data = try XCTUnwrap(body["data"] as? [String:Any])
                data["storage_object_id"] = winner
                rows.append(["data":data,"owner_npub":identity.npub,
                             "visibility":"private","row_id":try XCTUnwrap(body["row_id"])])
                return (200,Data("{}".utf8))
            }
            return (200,try JSONSerialization.data(withJSONObject:["completed_at":"2026-01-01T00:00:00Z","sha256_hex":book.id,"size_bytes":String(size)]))
        }
        #if targetEnvironment(macCatalyst)
        if usingFolder {
            try await model.importFolder(folder)
            XCTAssertTrue(model.importReport?.contains("failed 1") == true)
        } else {
            model.receiveEPUBs(.success([sample,sample]),selection:model.contextID)
        }
        for _ in 0..<200 where model.busy { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertEqual(model.transfers.count,1)
        XCTAssertEqual(model.transfers.first?.bookID,book.id)
        #else
        try model.enqueueUpload(book)
        #endif
        await model.transferTask?.value
        XCTAssertEqual(model.transfers.first?.state,"Failed")
        XCTAssertTrue(model.uploadNotice?.contains("not confirmed") == true)
        XCTAssertEqual(rows.count,1)
        visible = true
        model.retryTransfer(try XCTUnwrap(model.transfers.first?.id))
        await model.transferTask?.value
        XCTAssertEqual(rows.count,1)
        XCTAssertEqual(model.transfers.first?.state,"Complete",model.uploadNotice ?? "")
        XCTAssertEqual(LibraryModel(directory:root).transfers.first?.state,"Complete")
        #if targetEnvironment(macCatalyst)
        var api = try model.tower()
        api.transport = model.transferSession
        let catalog = try await api.catalog(next)
        XCTAssertEqual(catalog.map(\.id),[book.id])
        XCTAssertEqual(catalog.first?.object,winner)
        if usingFolder {
            XCTAssertEqual(model.transfers.first?.abandonedObjects,[object])
            XCTAssertNil(model.transfers.first?.preparedObject)
        }
        model.remote = catalog
        try await model.importFolder(folder)
        await model.transferTask?.value
        XCTAssertEqual(rows.count,1)
        XCTAssertEqual(model.transfers.first?.state,"Complete")
        XCTAssertEqual(model.disk.books.count,2)
        XCTAssertEqual(model.transfers.count,1)
        XCTAssertEqual(model.disk.workspace,next)
        #endif
    }

    @MainActor func testMissingBooksRefreshAndDestinationGuard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = LibraryModel(directory:root)
        let identity = try Identity.create()
        model.identity = identity
        let workspace = Workspace(id:UUID().uuidString,app:identity.npub,label:"Target")
        model.disk.workspace = workspace
        model.disk.origin = "https://fixture.invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        model.transferSession = URLSession(configuration:config)
        defer { model.transferSession.invalidateAndCancel(); FixtureProtocol.handler = nil }
        let book = Book(id:String(repeating:"a",count:64),title:"Older",authors:[])
        let other = Book(id:String(repeating:"b",count:64),title:"Other",authors:[])
        model.disk.books = [book,other]
        for item in model.disk.books { try Data([1]).write(to:model.file(item)) }
        model.remote = [RemoteBook(id:book.id,object:UUID().uuidString,size:1,title:book.title,authors:[])]
        let foreign = Workspace(id:UUID().uuidString,app:identity.npub,label:"Other")
        model.transfers = [LibraryTransfer(direction:"Download",bookID:other.id,title:other.title,workspace:foreign,origin:model.disk.origin,state:"Complete"),
                           LibraryTransfer(direction:"Upload",bookID:book.id,title:book.title,workspace:workspace,origin:model.disk.origin,state:"Complete")]
        FixtureProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod,"GET")
            return (200,Data(#"{"rows":[]}"#.utf8))
        }
        let plan = try await model.checkMissingBooks()
        XCTAssertEqual(plan.books.map(\.id),[book.id])
        model.disk.workspace = foreign
        XCTAssertThrowsError(try model.uploadMissing(plan,selected:[book.id]))
        model.disk.workspace = workspace
        model.transferTask = Task {}
        XCTAssertThrowsError(try model.uploadMissing(plan,selected:[]))
        try model.uploadMissing(plan,selected:[book.id])
        XCTAssertEqual(model.transfers.map(\.state),["Complete","Queued"])
    }

    func testNewUploadAndRepeatUseOneStorageObjectAndPrivateRow() async throws {
        let identity = try Identity.create()
        var api = try Tower(origin:"https://fixture.invalid",identity:identity)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        api.transport = URLSession(configuration:config)
        defer { api.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
        let workspace = Workspace(id:UUID().uuidString,app:identity.npub,label:"Fixture")
        let bytes = Data("fixture".utf8)
        let hash = SHA256Hex.of(bytes)
        let object = UUID().uuidString
        var writes = [String]()
        var rows = [[String:Any]]()
        FixtureProtocol.handler = { request in
            let path = request.url!.path
            let method = request.httpMethod!
            if method != "GET" { writes.append(method) }
            var body = [String:Any]()
            if path.hasSuffix("/rows") {
                if method == "POST" {
                    let stream = request.httpBodyStream ?? InputStream(data:request.httpBody ?? Data())
                    stream.open()
                    defer { stream.close() }
                    var row = try XCTUnwrap(JSONSerialization.jsonObject(with:stream) as? [String:Any])
                    XCTAssertEqual(row["visibility"] as? String,"private")
                    XCTAssertEqual(row["row_id"] as? String,identity.publicKey+"."+hash)
                    row["owner_npub"] = identity.npub
                    rows.append(row)
                }
                body["rows"] = rows
            } else if path.hasSuffix("/prepare") {
                body = ["object_id":object,"upload_url":"https://fixture.invalid/api/v4/storage/"+object,"is_public":false]
            } else if method == "GET" {
                body = ["completed_at":"2026-01-01T00:00:00Z","sha256_hex":hash,"size_bytes":bytes.count]
            }
            return (200,try JSONSerialization.data(withJSONObject:body))
        }
        for _ in 0..<2 {
            let saved = try await api.upload(bytes,hash:hash,title:"Fixture",authors:[],workspace:workspace)
            XCTAssertEqual(saved.object,object)
        }
        XCTAssertEqual(writes,["POST","PUT","POST","POST"])
    }

    @MainActor func testUnwritableCheckpointStopsBeforeSendingBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = LibraryModel(directory:root)
        let identity = try Identity.create()
        model.identity = identity
        model.disk.workspace = Workspace(id:UUID().uuidString,app:identity.npub,label:"Fixture")
        model.disk.origin = "https://fixture.invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        model.transferSession = URLSession(configuration:config)
        defer { model.transferSession.invalidateAndCancel(); FixtureProtocol.handler = nil }
        let queue = model.transferFile
        let object = UUID().uuidString
        let bytes = Data("fixture".utf8)
        let book = Book(id:SHA256Hex.of(bytes),title:"Fixture",authors:[])
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try bytes.write(to:model.file(book))
        FixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("/rows") { return (200,Data(#"{"rows":[]}"#.utf8)) }
            XCTAssertTrue(request.url!.path.hasSuffix("/prepare"))
            try FileManager.default.removeItem(at:queue)
            try FileManager.default.createDirectory(at:queue,withIntermediateDirectories:false)
            return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"upload_url":"https://fixture.invalid/api/v4/storage/"+object]))
        }
        try model.enqueueUpload(book)
        await model.transferTask?.value
        XCTAssertEqual(model.transfers.first?.preparedObject,object)
        XCTAssertEqual(model.transfers.first?.state,"Failed")
    }
}
