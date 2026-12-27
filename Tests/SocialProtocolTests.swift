import XCTest
@testable import Alexandria

final class SocialProtocolTests: XCTestCase {
  func identity(_ n: Int) throws -> Identity { try Identity(String(repeating:"0",count:63) + String(n)) }
  func testDistinctIdentityGiftWrapAndOutsiderDenial() throws {
    let a = try identity(1), b = try identity(2), outsider = try identity(3)
    let ref = try SocialBookReference(sha256:String(repeating:"a",count:64))
    let template = try SocialEvents.review(ref:ref,book:.init(title:"Permitted fixture",authors:["Author"]),text:"A family review",rating:4)
    let wrapped = try SocialGiftWrap.wrap(template:template,author:a,recipient:b.publicKey)
    XCTAssertNotEqual(wrapped.pubkey,a.publicKey)
    XCTAssertEqual(wrapped.tags,[["p",b.publicKey]])
    XCTAssertFalse(wrapped.content.contains("family"))
    let rumor = try SocialGiftWrap.unwrap(wrapped,identity:b)
    XCTAssertEqual(rumor.pubkey,a.publicKey); XCTAssertEqual(rumor.content,"A family review")
    XCTAssertThrowsError(try SocialGiftWrap.unwrap(wrapped,identity:outsider))
    let reply = try SocialEvents.reply(ref:ref,parentId:rumor.id,parentAuthor:a.publicKey,text:"Son replies")
    let returned = try SocialGiftWrap.unwrap(SocialGiftWrap.wrap(template:reply,author:b,recipient:a.publicKey),identity:a)
    XCTAssertEqual(returned.tag("e"),rumor.id); XCTAssertEqual(returned.tag("p"),a.publicKey)
    XCTAssertEqual(returned.tag("K"),"alexandria:epub")
  }
  func testForgedRumorAuthorAndExpirationRejected() throws {
    let a = try identity(1), b = try identity(2)
    let t = NostrEventTemplate(kind:1111,tags:[],content:"test")
    let rumor = SocialRumor(template:t,pubkey:b.publicKey)
    let seal = try a.sign(kind:13,tags:[],content:NIP44.encrypt(JSONEncoder().encode(rumor),key:a.conversationKey(peerPublicKey:b.publicKey)))
    let ephemeral = try identity(3)
    let wrap = try ephemeral.sign(kind:1059,tags:[["p",b.publicKey]],content:NIP44.encrypt(JSONEncoder().encode(seal),key:ephemeral.conversationKey(peerPublicKey:b.publicKey)))
    XCTAssertThrowsError(try SocialGiftWrap.unwrap(wrap,identity:b))
    let expired = try SocialGiftWrap.wrap(template:t,author:a,recipient:b.publicKey,expiration:1)
    XCTAssertThrowsError(try SocialGiftWrap.unwrap(expired,identity:b))
  }
  func testAndroidISBNAndHighlightContract() throws {
    XCTAssertEqual(SocialISBN.normalize("urn:isbn:0-306-40615-2"),"9780306406157")
    XCTAssertNil(SocialISBN.normalize("9780306406158"))
    let ref = try SocialBookReference(isbn:"9780306406157")
    let event = try SocialEvents.highlight(ref:ref,book:.init(title:"A book",authors:["An author"],isbn:ref.isbn),text:"The exact quotation.",comment:"My comment")
    XCTAssertEqual(event.kind,9802); XCTAssertEqual(event.content,"The exact quotation.")
    XCTAssertFalse(event.tags.contains { ["r","e","a","p","context","imeta"].contains($0[0]) })
    XCTAssertTrue(event.tags.contains(["i","isbn:9780306406157"]))
    XCTAssertTrue(event.tags.contains(["l","highlight","org.wingman.alexandria"]))
    XCTAssertThrowsError(try SocialEvents.cleanHighlight("forged\u{202e}quote"))
    XCTAssertEqual(SocialBookReference.parse("alexandria:epub:sha256:" + String(repeating:"b",count:64))?.sha256,String(repeating:"b",count:64))
  }
  func testAndroidPrivateGroupDoesNotExposeMembers() throws {
    let a = try identity(1), b = try identity(2)
    let group = try SocialEvents.group(id:"fixture",name:"Family",members:[b.publicKey],updatedAt:42,identity:a)
    XCTAssertEqual(group.tags,[["d","alexandria-fixture"]])
    XCTAssertFalse(group.content.contains("Family")); XCTAssertFalse(group.content.contains(b.publicKey))
    let clear = try NIP44.decrypt(group.content,key:a.conversationKey())
    let items = try XCTUnwrap(JSONSerialization.jsonObject(with:clear) as? [[String]])
    XCTAssertTrue(items.contains(["alexandria-updated","42"])); XCTAssertTrue(items.contains(["p",b.publicKey]))
    XCTAssertThrowsError(try NIP44.decrypt(group.content,key:b.conversationKey()))
  }
  func testOutboxDurabilityNarrowingAndRetryRetainsSignedBytes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    let a = try identity(1), b = try identity(2)
    let event = try SocialGiftWrap.wrap(template:.init(kind:1111,tags:[],content:"review"),author:a,recipient:b.publicKey)
    let outbox = try SocialOutbox(directory:directory)
    let id = try await outbox.enqueue(label:"review",key:"review:fixture",generation:1,revision:"pub:1",deliveries:[.init(event:event,relays:["wss://relay.example.test"],recipient:b.publicKey)])
    let restored = try SocialOutbox(directory:directory)
    let before = await restored.items(); XCTAssertEqual(before.first?.deliveries.first?.event,event)
    try await restored.flush(identity:a,allowedRecipients:[],revisions:["review:fixture":"pub:1"],audiences:["review:fixture":[]])
    let dropped = await restored.items(); XCTAssertEqual(dropped.first?.deliveries.first?.status["wss://relay.example.test"],"rejected:recipient removed from audience")
    try await restored.retry(id:id)
    let retried = await restored.items(); XCTAssertEqual(retried.first?.deliveries.first?.event,event)
    try await restored.cancel(key:"review:fixture")
    let cancelled = await restored.items(); XCTAssertTrue(cancelled.first?.cancelled == true)
    let reloaded = try SocialOutbox(directory:directory); let persisted = await reloaded.items(); XCTAssertTrue(persisted.first?.cancelled == true)
  }
  func testRelayFiltersAndBlobURLPinning() throws {
    let a = try identity(1)
    let e = try a.sign(kind:1111,tags:[["I","isbn:9780306406157"]],content:"test")
    XCTAssertTrue(SocialRelay.matches(e,filter:["kinds":[1111],"authors":[a.publicKey],"#I":["isbn:9780306406157"]]))
    XCTAssertFalse(SocialRelay.matches(e,filter:["#I":["isbn:wrong"]]))
    let hash = String(repeating:"a",count:64)
    XCTAssertTrue(SocialEvents.validBlobURL("https://example.test/" + hash + ".bin",sha:hash))
    XCTAssertFalse(SocialEvents.validBlobURL("https://example.test/" + hash + "?redirect=1",sha:hash))
  }
  func testSocialConfigEnvelopeAndAndroidMerge() throws {
    let a = try identity(1), outsider = try identity(2)
    var first = SocialConfig(), second = SocialConfig()
    try first.set(collection:"groups",key:"g",value:["id":"g","name":"Old","members":[],"updatedAt":1,"deleted":false])
    try second.set(collection:"groups",key:"g",value:["id":"g","name":"Deleted","members":[],"updatedAt":2,"deleted":true])
    try first.set(collection:"publications",key:"f",value:["key":"f","audience":["kind":"group","groupId":"g"],"at":1,"recipients":[a.publicKey],"everRecipients":[],"publicEventIds":["old"],"objectId":"object"])
    try second.set(collection:"publications",key:"f",value:["key":"f","audience":["kind":"private"],"at":2,"recipients":[],"publicEventIds":["new"],"withdrawn":true])
    var unicodeA = SocialConfig(), unicodeB = SocialConfig()
    try unicodeA.set(collection:"groups",key:"tie",value:["id":"tie","name":"\u{e000}","members":[],"updatedAt":10])
    try unicodeB.set(collection:"groups",key:"tie",value:["id":"tie","name":"\u{1f600}","members":[],"updatedAt":10])
    XCTAssertEqual(unicodeA.merged(with:unicodeB).map(collection:"groups")["tie"]?.object["name"],.string("\u{e000}"),"Kotlin compares raw UTF-16, so BMP E000 sorts above surrogate D83D")
    let merged = first.merged(with:second)
    XCTAssertEqual(merged.map(collection:"groups")["g"]?.object["deleted"],.bool(true))
    let publication = merged.map(collection:"publications")["f"]!.object
    XCTAssertEqual(publication["objectId"],.string("object"))
    XCTAssertTrue(publication["everRecipients"]!.array.contains(.string(a.publicKey)))
    XCTAssertEqual(publication["publicEventIds"]?.array,[.string("old"),.string("new")])
    let sealed = try SocialEnvelope.seal(merged,identity:a)
    XCTAssertFalse(sealed.content.contains("Old"))
    XCTAssertEqual(try SocialEnvelope.open(sealed,identity:a),merged)
    XCTAssertThrowsError(try SocialEnvelope.open(sealed,identity:outsider))
    XCTAssertEqual(SocialConfig.render(.object(["kind":.string("private")]),type:"Audience"),"Audience(kind=private, groupId=null)")
  }

  func testExplicitOutboxCleanupRetainsPendingAndRetryableFailedEvents() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    let a = try identity(1), b = try identity(2)
    let event = try a.sign(kind:1111,tags:[],content:"fixture")
    let relay = "wss://relay.example.test"
    var complete = SocialDelivery(event:event,relays:[relay]); complete.status[relay] = "ok"
    var rejected = SocialDelivery(event:event,relays:[relay]); rejected.status[relay] = "rejected:permission"
    let pending = SocialDelivery(event:event,relays:[relay])
    var retryable = SocialDelivery(event:event,relays:[relay]); retryable.status[relay] = "failed:offline"
    let exhausted = SocialOutboxItem(label:"failed but retryable",key:nil,generation:0,revision:nil,deliveries:[retryable],attempts:8)
    let cancelled = SocialOutboxItem(label:"cancelled",key:nil,generation:0,revision:nil,deliveries:[pending],cancelled:true)
    let records = [SocialOutboxItem(label:"accepted",key:nil,generation:0,revision:nil,deliveries:[complete]),SocialOutboxItem(label:"rejected",key:nil,generation:0,revision:nil,deliveries:[rejected]),SocialOutboxItem(label:"pending",key:nil,generation:0,revision:nil,deliveries:[pending]),exhausted,cancelled]
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    try JSONEncoder().encode(records).write(to:directory.appendingPathComponent("social-outbox.json"))
    let queue = try SocialOutbox(directory:directory)
    let removed = try await queue.removeCompleted(); XCTAssertEqual(removed,3)
    let remaining = await queue.items(); XCTAssertEqual(remaining.map(\.label),["pending","failed but retryable"])
    let reopened = try SocialOutbox(directory:directory); let restored = await reopened.items(); XCTAssertEqual(restored,remaining)
    // A private entry held for audience refresh remains untouched by cleanup.
    let wrap = try SocialGiftWrap.wrap(template:.init(kind:1111,tags:[],content:"private"),author:a,recipient:b.publicKey)
    try await reopened.enqueue(label:"held",deliveries:[.init(event:wrap,relays:[relay],recipient:b.publicKey)])
    let secondRemoved = try await reopened.removeCompleted(); XCTAssertEqual(secondRemoved,0)
    let kept = await reopened.items(); XCTAssertEqual(kept.count,3)
  }
  func testNativeRelayURLsRejectUnsupportedFIPSTransport() {
    XCTAssertTrue(SocialRelay.validURL("wss://relay.example.test"))
    XCTAssertFalse(SocialRelay.validURL("wss://relay.example.fips"))
    XCTAssertFalse(SocialRelay.validURL("wss://relay.example.FIPS."))
    XCTAssertFalse(SocialRelay.validURL("ws://relay.example.test"))
    XCTAssertFalse(SocialRelay.validURL("wss://user:secret@relay.example.test"))
  }

}
