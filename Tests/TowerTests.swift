import XCTest
@testable import Alexandria

final class FixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int,Data))?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status,body) = try Self.handler!(request)
            client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:body); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    override func stopLoading() {}
}
final class TowerTests: XCTestCase {
    func testPrivateCatalogSignedRequestsAndVerifiedDownload() async throws {
        let identity = try Identity(String(repeating:"0",count:63)+"1")
        var tower = try Tower(origin:"https://fixture.invalid",identity:identity)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        tower.transport = URLSession(configuration:config)
        defer { tower.transport.invalidateAndCancel(); FixtureProtocol.handler = nil }
        let bytes = Data("epub download integrity fixture".utf8)
        let hash = SHA256Hex.of(bytes)
        let object = "11111111-1111-4111-8111-111111111111"
        let workspace = Workspace(id:"22222222-2222-4222-8222-222222222222",app:identity.npub,label:"Fixture")
        var paths: [String] = []
        FixtureProtocol.handler = { request in
            let auth = try XCTUnwrap(request.value(forHTTPHeaderField:"Authorization"))
            let data = try XCTUnwrap(Data(base64Encoded:String(auth.dropFirst(6))))
            let event = try JSONDecoder().decode(NostrEvent.self,from:data)
            XCTAssertTrue(Identity.verify(event)); XCTAssertEqual(event.kind,27235)
            XCTAssertTrue(event.tags.contains(["u",request.url!.absoluteString]))
            XCTAssertTrue(event.tags.contains(["method",request.httpMethod!]))
            paths.append(request.url!.path)
            if request.url!.path.hasSuffix("/rows") {
                XCTAssertEqual(request.value(forHTTPHeaderField:"x-flightdeck-pg-app-npub"),workspace.app)
                let row: [String:Any] = ["row_id":identity.publicKey+"."+hash,"owner_npub":identity.npub,"visibility":"private","data":["v":1,"sha256":hash,"storage_object_id":object,"size_bytes":bytes.count,"title":"Fixture","authors":["Author"]]]
                return (200,try JSONSerialization.data(withJSONObject:["rows":[row]]))
            }
            if request.url!.path.hasSuffix("/content") { return (200,bytes) }
            return (200,try JSONSerialization.data(withJSONObject:["object_id":object,"sha256_hex":hash.uppercased(),"size_bytes":String(bytes.count),"completed_at":"2026-01-01T00:00:00.000Z"]))
        }
        let books = try await tower.catalog(workspace)
        XCTAssertEqual(books.count,1); XCTAssertEqual(books[0].id,hash)
        let received = try await tower.download(books[0]); XCTAssertEqual(received,bytes)
        XCTAssertEqual(paths.count,3)
        var changed = books[0]; changed.id = String(repeating:"0",count:64)
        do { _ = try await tower.download(changed); XCTFail("Changed metadata must be refused") } catch {}
    }
}

extension TowerTests {
    func testStorageMetadataRequiresCompletedMatchingObject() throws {
        let book = RemoteBook(id:SHA256Hex.of(Data([1])),object:UUID().uuidString,size:1,title:"Fixture",authors:[])
        let valid: [String:Any] = ["size_bytes":1,"sha256_hex":book.id,"completed_at":"2026-01-01T00:00:00Z"]
        try Tower.verifyDownloadMetadata(valid,for:book)
        let invalid: [String:[Any]] = [
            "size_bytes":[true,0,2,-1,1.5,"+1"," 1","1.0","1e0","99999999999999999999"],
            "sha256_hex":["",String(repeating:"a",count:64)],
            "completed_at":["","pending",true,123]
        ]
        for (field,values) in invalid {
            for value in values + [NSNull()] {
                var meta = valid
                meta[field] = value
                XCTAssertThrowsError(try Tower.verifyDownloadMetadata(meta,for:book),field)
            }
            XCTAssertThrowsError(try Tower.verifyDownloadMetadata(valid.filter { $0.key != field },for:book))
        }
    }

    @MainActor func testRetrySavedDownloadVerifiesContentBeforeImport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let identity = try Identity.create()
        let workspace = Workspace(id:UUID().uuidString,app:identity.npub,label:"Fixture")
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub")))
        let hash = SHA256Hex.of(bytes)
        let job = LibraryTransfer(direction:"Download",bookID:hash,title:"Fixture",object:UUID().uuidString,
                                  size:bytes.count,workspace:workspace,origin:"https://fixture.invalid",
                                  state:"Failed",error:"Storage metadata does not match the catalog")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try JSONEncoder().encode([job]).write(to:directory.appendingPathComponent("transfers.json"))
        let model = LibraryModel(directory:directory)
        model.identity = identity
        model.disk.workspace = workspace
        model.disk.origin = job.origin
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        model.transferSession = URLSession(configuration:config)
        defer { model.transferSession.invalidateAndCancel(); FixtureProtocol.handler = nil }
        var corrupt = bytes
        corrupt[0] ^= 1
        for content in [Data(bytes.dropLast()),corrupt,bytes] {
            FixtureProtocol.handler = { request in
                if request.url!.path.hasSuffix("/content") { return (200,content) }
                return (200,try JSONSerialization.data(withJSONObject:[
                    "size_bytes":String(bytes.count),"sha256_hex":hash,"completed_at":"2026-01-01T00:00:00Z"]))
            }
            model.retryTransfer(job.id)
            await model.transferTask?.value
            XCTAssertEqual(model.transfers.map(\.id),[job.id])
            if content != bytes {
                XCTAssertEqual(model.transfers.first?.state,"Failed")
                XCTAssertTrue(model.disk.books.isEmpty)
                XCTAssertTrue(model.transfers.first?.error?.contains(content.count == bytes.count ? "SHA-256" : "size") == true)
            }
        }
        XCTAssertEqual(model.transfers.first?.state,"Complete",model.transfers.first?.error ?? "")
        let book = try XCTUnwrap(model.disk.books.first)
        XCTAssertEqual(try Data(contentsOf:model.file(book)),bytes)
        XCTAssertEqual(LibraryModel(directory:directory).disk.books.first?.id,hash)
    }
}
