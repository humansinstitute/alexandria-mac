import XCTest
import ReadiumShared
@testable import Alexandria

/// Real HTTPS/WSS client paths against an explicitly isolated protocol fixture.
/// This is not live NStack workspace or Android device acceptance.
final class FamilyAcceptanceTests: XCTestCase {
  let origin = "https://localhost:18443"
  let relayURL = "wss://localhost:18443"
  func health() async throws -> [String:Any] {
    do { let (data,response) = try await URLSession.shared.data(from:URL(string:origin + "/fixture/health")!); guard (response as? HTTPURLResponse)?.statusCode == 200, let json = try JSONSerialization.jsonObject(with:data) as? [String:Any], json["fixture"] as? Bool == true else { throw XCTSkip("Isolated TLS family fixture is not running") }; return json }
    catch { throw XCTSkip("Isolated TLS family fixture unavailable; never substitute production: \(error.localizedDescription)") }
  }
  func setup(_ members: [String]) async throws {
    var request = URLRequest(url:URL(string:origin + "/fixture/setup")!); request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject:["members":members]); let (_,response) = try await URLSession.shared.data(for:request); XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
  }
  @MainActor func testFamilyEPUBDiscussionPrivateStateOutsiderRevocationAndRelaunch() async throws {
    let fixture = try await health()
    let a = try Identity.create(), b = try Identity.create(), outsider = try Identity.create()
    try await setup([a.publicKey,b.publicKey])
    let workspace = Workspace(id:try XCTUnwrap(fixture["workspace"] as? String),app:alexandriaApp,label:"Isolated family fixture")
    let towerA = try Tower(origin:origin,identity:a), towerB = try Tower(origin:origin,identity:b), towerOutsider = try Tower(origin:origin,identity:outsider)
    let epub = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
    let bytes = try Data(contentsOf:epub), hash = SHA256Hex.of(bytes)
    let encrypted = try SharedEPUB.encrypt(bytes)
    let copy = ShareCopy(mode:"encrypted",bookHash:hash,title:"Permitted public-domain fixture")
    var objectID: String?
    let published = try await towerA.publishCopy(encrypted.bytes,contentType:"application/octet-stream",fileName:"alexandria-share.bin",copy:copy,workspace:workspace) { objectID = $0 }
    XCTAssertNotNil(objectID)
    let book = SocialBook(title:"Pride and Prejudice",authors:["Jane Austen"])
    let file = try SocialEvents.privateFile(recipient:b.publicKey,url:published.1,keyHex:encrypted.key.hex,nonceHex:encrypted.nonce.hex,cipherSHA:SHA256Hex.of(encrypted.bytes),plainSHA:hash,size:Int64(bytes.count),book:book)
    let wrap = try SocialGiftWrap.wrap(template:file,author:a,recipient:b.publicKey)
    let relay = SocialRelay()
    let acceptance = try await relay.publish(event:wrap,relay:relayURL,identity:a); XCTAssertEqual(acceptance,"ok")
    // Different client instance simulates recipient reconnecting with its own identity.
    let recipientRelay = SocialRelay()
    let incoming = try await recipientRelay.query(relay:relayURL,filter:["kinds":[1059],"#p":[b.publicKey]],identity:b)
    let rumor = try SocialGiftWrap.unwrap(try XCTUnwrap(incoming.first(where:{$0.id == wrap.id})),identity:b)
    XCTAssertEqual(rumor.pubkey,a.publicKey); XCTAssertThrowsError(try SocialGiftWrap.unwrap(wrap,identity:outsider))
    let shared = SharedEPUB(url:try XCTUnwrap(URL(string:rumor.content)),plaintextHash:try XCTUnwrap(rumor.tag("ox")),size:try XCTUnwrap(Int(rumor.tag("size") ?? "")),ciphertextHash:rumor.tag("x"),key:Data(hex:try XCTUnwrap(rumor.tag("decryption-key"))),nonce:Data(hex:try XCTUnwrap(rumor.tag("decryption-nonce"))))
    let received = try await shared.download(); XCTAssertEqual(received,bytes)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    let downloaded = directory.appendingPathComponent("received.epub"); try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true); try received.write(to:downloaded)
    let library = LibraryModel(directory:directory.appendingPathComponent("recipient")); library.identity = b
    let imported = try await library.importBook(downloaded)
    let publication = try await library.open(library.file(imported))
    XCTAssertFalse(publication.readingOrder.isEmpty); XCTAssertEqual(imported.id,hash)
    let relaunched = LibraryModel(directory:library.directory); relaunched.identity = b
    XCTAssertTrue(relaunched.disk.books.contains(where:{$0.id == hash}))
    let ref = try SocialBookReference(sha256:hash)
    let review = try SocialEvents.review(ref:ref,book:book,text:"A shares a review",rating:5)
    let reviewWrap = try SocialGiftWrap.wrap(template:review,author:a,recipient:b.publicKey)
    _ = try await relay.publish(event:reviewWrap,relay:relayURL,identity:a)
    let readReview = try SocialGiftWrap.unwrap(reviewWrap,identity:b)
    let reply = try SocialEvents.reply(ref:ref,parentId:readReview.id,parentAuthor:a.publicKey,text:"B replies")
    let replyWrap = try SocialGiftWrap.wrap(template:reply,author:b,recipient:a.publicKey)
    _ = try await recipientRelay.publish(event:replyWrap,relay:relayURL,identity:b)
    let aInbox = try await relay.query(relay:relayURL,filter:["kinds":[1059],"#p":[a.publicKey]],identity:a)
    let readReply = try SocialGiftWrap.unwrap(try XCTUnwrap(aInbox.first(where:{$0.id == replyWrap.id})),identity:a)
    XCTAssertEqual(readReply.tag("e"),readReview.id); XCTAssertEqual(readReply.content,"B replies")
    var privateState = ReadingState(); var state = BookState(); state.position = .init(locator:"private-chapter",progression:0.4,stamp:.init(wall:1,counter:0,device:"a")); state.notes["private-note"] = .init(id:"private-note",locator:"private-chapter",text:"Only A can read this personal note",label:"Personal",progression:0.4,createdAt:1,deleted:false,stamp:.init(wall:1,counter:0,device:"a")); state.bookmarks["private-bookmark"] = .init(id:"private-bookmark",locator:"private-chapter",text:nil,label:"Private bookmark",progression:0.4,createdAt:1,deleted:false,stamp:.init(wall:1,counter:0,device:"a")); privateState.books[hash] = state
    let sealed = try Envelope.seal(privateState,identity:a)
    XCTAssertFalse(sealed.content.contains("Only A")); XCTAssertFalse(sealed.content.contains("private-chapter")); XCTAssertEqual(try Envelope.open(sealed,identity:a).books[hash]?.notes["private-note"]?.text,"Only A can read this personal note")
    try await towerA.put(workspace,"alexandria.state",suffix:"fixture-a",data:["envelope":String(data:try JSONEncoder().encode(sealed),encoding:.utf8)!])
    XCTAssertThrowsError(try Envelope.open(sealed,identity:b)); XCTAssertThrowsError(try Envelope.open(sealed,identity:outsider))
    let denied = try await towerOutsider.raw("GET",towerOutsider.base(workspace) + "/apps/\(alexandriaApp)/db/alexandria.state/rows",app:workspace.app)
    XCTAssertEqual(denied.1,403)
    let otherRows = try await towerB.raw("GET",towerB.base(workspace) + "/apps/\(alexandriaApp)/db/alexandria.state/rows",app:workspace.app)
    let otherJSON = try JSONSerialization.jsonObject(with:otherRows.0) as? [String:Any]; XCTAssertEqual((otherJSON?["rows"] as? [Any])?.count,0)
    try await towerA.revokeCopy(try XCTUnwrap(objectID),workspace:workspace)
    do { _ = try await shared.download(); XCTFail("Revoked URL still downloaded") } catch {}
    XCTAssertEqual(try Data(contentsOf:downloaded),bytes,"Revocation must preserve already downloaded data")
    // Restart-safe delivery is narrowed before sending, so no old private event escapes.
    let queueDirectory = directory.appendingPathComponent("outbox")
    let queue = try SocialOutbox(directory:queueDirectory)
    try await queue.enqueue(label:"pending private",key:"fixture",generation:1,deliveries:[.init(event:wrap,relays:[relayURL],recipient:b.publicKey)])
    let restartedQueue = try SocialOutbox(directory:queueDirectory)
    try await restartedQueue.flush(identity:a,allowedRecipients:[b.publicKey],audiences:["fixture":[]])
    let held = await restartedQueue.items(); XCTAssertEqual(held.first?.deliveries.first?.status[relayURL],"rejected:recipient removed from audience")
  }
  func testNIP46BunkerActualWSSHandshakeSignEncryptionRestore() async throws {
    let fixture = try await health(); let bunker = try XCTUnwrap(fixture["bunker"] as? String)
    let remote = try await RemoteSigner.connect(bunkerURL:bunker)
    XCTAssertNotEqual(remote.publicKey,try BunkerConnection(bunker).remotePublicKey,"Signer transport key differs from actual user key")
    defer { Task { try? await remote.disconnect() } }
    let local = try Identity.create()
    let template = NostrEventTemplate(kind:1111,tags:[["alt","Fixture remote signing"]],content:"Remote fixture signature")
    let event = try await remote.sign(template); XCTAssertTrue(Identity.verify(event)); XCTAssertEqual(event.pubkey,remote.publicKey); XCTAssertEqual(event.content,template.content)
    let cipher = try await remote.encrypt("Remote encrypted fixture",peer:local.publicKey)
    XCTAssertEqual(try String(data:NIP44.decrypt(cipher,key:local.conversationKey(peerPublicKey:remote.publicKey)),encoding:.utf8),"Remote encrypted fixture")
    let localCipher = try NIP44.encrypt(Data("Reply fixture".utf8),key:local.conversationKey(peerPublicKey:remote.publicKey))
    let clear = try await remote.decrypt(localCipher,peer:local.publicKey); XCTAssertEqual(clear,"Reply fixture")
    let interoperable = try SocialGiftWrap.wrap(template:.init(kind:1111,tags:[],content:"Independent gift-wrap decoder"),author:local,recipient:remote.publicKey)
    var decodeRequest = URLRequest(url:URL(string:origin + "/fixture/unwrap")!); decodeRequest.httpMethod = "POST"; decodeRequest.httpBody = try JSONSerialization.data(withJSONObject:["wrap":interoperable.jsonObject])
    let (decodeData,decodeResponse) = try await URLSession.shared.data(for:decodeRequest); XCTAssertEqual((decodeResponse as? HTTPURLResponse)?.statusCode,200)
    let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with:decodeData) as? [String:Any]); let decodedRumor = try XCTUnwrap(decoded["rumor"] as? [String:Any]); XCTAssertEqual(decodedRumor["content"] as? String,"Independent gift-wrap decoder"); XCTAssertEqual(decodedRumor["pubkey"] as? String,local.publicKey)
    let restored = try XCTUnwrap(RemoteSigner.restore(publicKey:remote.publicKey))
    let restoredEvent = try await restored.sign(template); XCTAssertEqual(restoredEvent.pubkey,remote.publicKey); XCTAssertTrue(Identity.verify(restoredEvent))
    var faultRequest = URLRequest(url:URL(string:origin + "/fixture/signer-fault")!); faultRequest.httpMethod = "POST"
    _ = try await URLSession.shared.data(for:faultRequest)
    do { _ = try await restored.sign(template); XCTFail("Remote changed template accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("different or invalid")) }
  }
}
