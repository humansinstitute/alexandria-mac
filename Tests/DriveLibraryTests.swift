import XCTest
@testable import Alexandria

final class DriveLibraryTests: XCTestCase {
  let file = "11111111-1111-4111-8111-111111111111"
  let object = "22222222-2222-4222-8222-222222222222"
  let channel = "33333333-3333-4333-8333-333333333333"
  let parent = "44444444-4444-4444-8444-444444444444"
  func context() throws -> (Tower,Workspace) {
    let identity = try Identity.create(); var tower = try Tower(origin:"https://drive-fixture.invalid",identity:identity)
    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
    tower.transport = URLSession(configuration:config)
    return (tower,Workspace(id:"55555555-5555-4555-8555-555555555555",app:identity.npub,label:"Drive fixture"))
  }
  func record(workspace: Workspace, bytes: Data, hash: String? = nil, storageObject: String? = nil) -> [String:Any] {
    ["file":["id":file,"workspace_id":workspace.id,"storage_object_id":storageObject ?? object,"display_name":"Permitted.epub","current_version":["storage_object":["sha256_hex":hash ?? SHA256Hex.of(bytes),"size_bytes":bytes.count]]]]
  }
  func testDriveDownloadUsesFileACLRouteAndFreshNIP98Context() async throws {
    let (tower,workspace) = try context(); defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let bytes = Data("PK permitted Drive fixture".utf8); var paths: [String] = []
    FixtureProtocol.handler = { request in
      let path = request.url!.path; paths.append(path)
      XCTAssertFalse(path.hasPrefix("/api/v4/storage/"),"Drive ACL must not be replaced by raw object authority")
      XCTAssertEqual(request.value(forHTTPHeaderField:"x-flightdeck-pg-app-npub"),workspace.app)
      let encoded = try XCTUnwrap(request.value(forHTTPHeaderField:"Authorization"))
      let event = try JSONDecoder().decode(NostrEvent.self,from:XCTUnwrap(Data(base64Encoded:String(encoded.dropFirst(6)))))
      XCTAssertTrue(Identity.verify(event)); XCTAssertEqual(event.pubkey,tower.identity.publicKey)
      XCTAssertTrue(event.tags.contains(["u",request.url!.absoluteString])); XCTAssertTrue(event.tags.contains(["method","GET"]))
      if path.hasSuffix("/object") { return (200,bytes) }
      return (200,try JSONSerialization.data(withJSONObject:self.record(workspace:workspace,bytes:bytes)))
    }
    let book = try await tower.driveBook(file,workspace:workspace)
    XCTAssertEqual(book.fileID,file); XCTAssertEqual(book.workspace,workspace)
    let downloaded = try await tower.download(book); XCTAssertEqual(downloaded,bytes)
    XCTAssertEqual(paths,[tower.base(workspace)+"/files/"+file,tower.base(workspace)+"/files/"+file,tower.base(workspace)+"/files/"+file+"/object"])
  }
  func testChangedDriveChecksumOrObjectFailsBeforeReadingBytes() async throws {
    let (tower,workspace) = try context(); defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let bytes = Data("PK original fixture".utf8); let hash = SHA256Hex.of(bytes)
    let queued = RemoteBook(id:hash,object:object,size:bytes.count,title:"Fixture",authors:[],fileID:file,workspace:workspace)
    for changeObject in [false,true] {
      var paths: [String] = []
      FixtureProtocol.handler = { request in
        paths.append(request.url!.path)
        return (200,try JSONSerialization.data(withJSONObject:self.record(workspace:workspace,bytes:bytes,hash:changeObject ? hash : String(repeating:"a",count:64),storageObject:changeObject ? "66666666-6666-4666-8666-666666666666" : self.object)))
      }
      do { _ = try await tower.download(queued); XCTFail("Changed queued Drive file accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
      XCTAssertEqual(paths.count,1); XCTAssertFalse(paths.first!.hasSuffix("/object"))
    }
  }
  func testDriveBodyIntegrityAndACLRefusalHaveNoStorageFallback() async throws {
    let (tower,workspace) = try context(); defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    let bytes = Data("PK original fixture".utf8)
    let queued = RemoteBook(id:SHA256Hex.of(bytes),object:object,size:bytes.count,title:"Fixture",authors:[],fileID:file,workspace:workspace)
    for deny in [false,true] {
      var paths: [String] = []
      FixtureProtocol.handler = { request in
        let path = request.url!.path; paths.append(path)
        if deny { return (403,Data("{}".utf8)) }
        if path.hasSuffix("/object") { return (200,Data(repeating:0,count:bytes.count)) }
        return (200,try JSONSerialization.data(withJSONObject:self.record(workspace:workspace,bytes:bytes)))
      }
      do { _ = try await tower.download(queued); XCTFail("Denied or tampered Drive body accepted") } catch {}
      XCTAssertFalse(paths.contains(where:{$0.hasPrefix("/api/v4/storage/")}))
      XCTAssertEqual(paths.count,deny ? 1 : 2)
    }
  }
  func testDriveFolderPaginationRechecksChannelParentAndEPUBType() async throws {
    let (tower,workspace) = try context(); defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    var queries: [[String:String]] = []
    let a = "66666666-6666-4666-8666-666666666666", b = "77777777-7777-4777-8777-777777777777"
    FixtureProtocol.handler = { request in
      let query = Dictionary(uniqueKeysWithValues:URLComponents(url:request.url!,resolvingAgainstBaseURL:false)!.queryItems!.map{($0.name,$0.value ?? "")}); queries.append(query)
      XCTAssertEqual(query["channel_id"],self.channel); XCTAssertEqual(query["parent_folder_id"],self.parent); XCTAssertEqual(query["limit"],"200")
      func row(_ id: String,_ name: String,_ type: String,_ channel: String,_ parent: String?) -> [String:Any] { var r: [String:Any] = ["id":id,"name":name,"type":type,"channel_id":channel]; if let parent { r["parent_folder_id"] = parent }; return r }
      if query["cursor"] == nil {
        return (200,try JSONSerialization.data(withJSONObject:["items":[row(a,"Accepted.EPUB","file",self.channel,self.parent),row(UUID().uuidString,"Wrong channel.epub","file",UUID().uuidString,self.parent),row(UUID().uuidString,"Wrong parent.epub","file",self.channel,nil),row(UUID().uuidString,"Skip.pdf","file",self.channel,self.parent)],"next_cursor":"next+page/"]))
      }
      XCTAssertEqual(query["cursor"],"next+page/")
      return (200,try JSONSerialization.data(withJSONObject:["items":[row(b,"Nested","folder",self.channel,self.parent)]]))
    }
    let found = try await tower.driveFolder(workspace,channel:channel,folder:parent)
    XCTAssertEqual(found.map(\.id),[a,b]); XCTAssertFalse(found[0].folder); XCTAssertTrue(found[1].folder); XCTAssertEqual(queries.count,2)
  }
  func testRepeatedDriveCursorRejectedAndRootParentUsesEmptyQuery() async throws {
    let (tower,workspace) = try context(); defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    var calls = 0
    FixtureProtocol.handler = { request in
      calls += 1; let c = URLComponents(url:request.url!,resolvingAgainstBaseURL:false)!
      XCTAssertEqual(c.queryItems?.first(where:{$0.name == "parent_folder_id"})?.value,"")
      return (200,try JSONSerialization.data(withJSONObject:["items":[["id":UUID().uuidString,"name":"Fixture.epub","type":"file","channel_id":self.channel,"parent_folder_id":NSNull()]],"next_cursor":"repeated"]))
    }
    do { _ = try await tower.driveFolder(workspace,channel:channel,folder:nil); XCTFail("Repeated cursor accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("cursor")) }
    XCTAssertEqual(calls,2)
  }
  func testPartialDriveContextFailsClosedWithoutRawStorageRequest() async throws {
    let (tower,workspace) = try context(); defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
    var requests = 0; FixtureProtocol.handler = { _ in requests += 1; return (200,Data("{}".utf8)) }
    for onlyFile in [true,false] {
      let book = RemoteBook(id:String(repeating:"a",count:64),object:object,size:100,title:"Fixture",authors:[],fileID:onlyFile ? file : nil,workspace:onlyFile ? nil : workspace)
      do { _ = try await tower.download(book); XCTFail("Partial Drive context accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("Incomplete Drive")) }
    }
    XCTAssertEqual(requests,0)
  }

}
