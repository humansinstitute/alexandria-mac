import XCTest
@testable import Alexandria

private actor ModelDeliveryLog {
    var events: [NostrEvent] = []
    func record(_ event: NostrEvent) { events.append(event) }
    func all() -> [NostrEvent] { events }
}

@MainActor final class SocialModelTests: XCTestCase {
    private func identity(_ number: Int) throws -> Identity { try Identity(String(repeating:"0",count:63)+String(number)) }
    private func model(_ identity: Identity, workspace: Bool = false) throws -> SocialModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("social-model-"+UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at:directory) }
        let library = LibraryModel(directory:directory)
        library.identity = identity
        if workspace { library.disk.origin = "https://fixture.invalid"; library.disk.workspace = Workspace(id:"22222222-2222-4222-8222-222222222222",app:identity.npub,label:"Isolated fixture") }
        let social = SocialModel(library:library)
        social.configSyncOverride = {}; social.deferDelivery = true; social.followsLoaded = true
        return social
    }
    private func inboxes(_ social: SocialModel, _ identities: [Identity]) {
        social.queryOverride = { filter in
            let requested = filter["authors"] as? [String] ?? []
            return try identities.filter{requested.contains($0.publicKey)}.map { try $0.sign(kind:10050,tags:[["relay","wss://fixture.invalid"]],content:"") }
        }
    }
    private func received(_ rumor: SocialRumor) -> SocialFeedItem { .init(id:rumor.id,author:rumor.pubkey,kind:rumor.kind,tags:rumor.tags,content:rumor.content,at:rumor.created_at,encrypted:true) }

    func testActualEPUBShareKeepsGroupPolicyAcrossRestartAndNarrowingEvenWhenRemovedMemberStillFollowed() async throws {
        let a = try identity(1), b = try identity(2), c = try identity(3)
        let social = try model(a,workspace:true); inboxes(social,[a,b,c])
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub")))
        let book = Book(id:SHA256Hex.of(bytes),title:"Permitted fixture",authors:["Jane Austen"])
        social.library.disk.books = [book]; try bytes.write(to:social.library.file(book))
        social.local.groups = [.init(id:"family",name:"Family",members:[b.publicKey,c.publicKey],updatedAt:1)]
        social.local.follows = try a.sign(kind:3,tags:[["p",b.publicKey]],content:"")
        var uploaded = Data()
        social.publishCopyOverride = { payload,_,_ in uploaded = payload; return ("11111111-1111-4111-8111-111111111111","https://fixture.invalid/"+SHA256Hex.of(payload)) }
        try await social.shareBook(book,mode:"encrypted",audience:"family",confirmed:true)
        let queued = try await social.queue().items()
        let original = try XCTUnwrap(queued.first{$0.key?.hasPrefix("file:") == true})
        XCTAssertEqual(social.local.policies[try XCTUnwrap(original.key)],"family")
        XCTAssertEqual(Set(original.deliveries.compactMap(\.recipient)),Set([a.publicKey,b.publicKey,c.publicKey]))
        XCTAssertFalse(uploaded == bytes)
        social.local.groups[0].members = [c.publicKey]; try social.save()
        let relaunched = SocialModel(library:social.library); relaunched.configSyncOverride = {}
        let log = ModelDeliveryLog(); relaunched.publisherOverride = { event,_,_ in await log.record(event); return "ok" }
        try await relaunched.flush()
        let heldEvents = await log.all(); XCTAssertTrue(heldEvents.isEmpty,"Relaunch must hold private work until audiences have been reread")
        relaunched.followsLoaded = true
        try await relaunched.flush()
        let sent = await log.all()
        XCTAssertFalse(sent.contains{$0.tags.contains(["p",b.publicKey])},"A former group member must not receive the key merely because they remain followed")
        let cWrap = try XCTUnwrap(sent.first{$0.tags.contains(["p",c.publicKey])})
        let rumor = try SocialGiftWrap.unwrap(cWrap,identity:c)
        XCTAssertEqual(try SharedEPUB.decrypt(uploaded,key:Data(hex:try XCTUnwrap(rumor.tag("decryption-key")))!,nonce:Data(hex:try XCTUnwrap(rumor.tag("decryption-nonce")))!),bytes)
        XCTAssertThrowsError(try SocialGiftWrap.unwrap(cWrap,identity:b))
        let final = try await relaunched.queue().items()
        XCTAssertEqual(final.first?.deliveries.map(\.event),original.deliveries.map(\.event),"Retry must retain signed bytes")
    }

    func testPrivateReviewAndReplyUseSameRumorRootForSenderAndRecipientInActualModels() async throws {
        let a = try identity(1), b = try identity(2)
        let sender = try model(a), recipient = try model(b); inboxes(sender,[a,b]); inboxes(recipient,[a,b])
        sender.local.groups = [.init(id:"family",name:"Family",members:[b.publicKey],updatedAt:1)]
        let ref = try SocialBookReference(sha256:String(repeating:"a",count:64))
        let template = try SocialEvents.review(ref:ref,book:.init(title:"Permitted book",authors:[]),text:"A private family review")
        try await sender.enqueue(template,audience:"family",key:"review:fixture",label:"Review")
        let outbox = try await sender.queue().items()
        let review = try XCTUnwrap(outbox.first)
        let bRumor = try SocialGiftWrap.unwrap(XCTUnwrap(review.deliveries.first{$0.recipient == b.publicKey}).event,identity:b)
        let aRumor = try SocialGiftWrap.unwrap(XCTUnwrap(review.deliveries.first{$0.recipient == a.publicKey}).event,identity:a)
        XCTAssertEqual(aRumor.id,bRumor.id)
        XCTAssertFalse(bRumor.tags.contains{$0.first == "p"},"Android metadata rumors do not acquire per-recipient tags")
        recipient.ingest(received(bRumor))
        let replyTemplate = try SocialEvents.reply(ref:ref,parentId:bRumor.id,parentAuthor:a.publicKey,text:"A reply from the other identity")
        try await recipient.enqueue(replyTemplate,audience:"direct",key:"comment:fixture",label:"Reply",directRecipients:[a.publicKey])
        let replyOutbox = try await recipient.queue().items()
        let replyDelivery = try XCTUnwrap(replyOutbox.first?.deliveries.first{$0.recipient == a.publicKey})
        let replyRumor = try SocialGiftWrap.unwrap(replyDelivery.event,identity:a)
        sender.ingest(received(replyRumor))
        let ownReview = try XCTUnwrap(sender.local.feed.first{$0.id == aRumor.id})
        XCTAssertEqual(sender.replies(to:ownReview).map(\.content),["A reply from the other identity"])
        let theirReview = try XCTUnwrap(recipient.local.feed.first{$0.id == bRumor.id})
        XCTAssertEqual(recipient.replies(to:theirReview).map(\.content),["A reply from the other identity"])
        XCTAssertFalse(template.tags.contains{["locator","progression","position","notes","bookmarks"].contains($0.first ?? "")})
    }

    func testLegacyPerRecipientRumorAliasesStillConnectRepliesToSendersOwnCopy() async throws {
        let a = try identity(1), b = try identity(2), social = try model(try identity(1))
        let ref = try SocialBookReference(sha256:String(repeating:"b",count:64))
        var template = try SocialEvents.review(ref:ref,book:.init(title:"Legacy review",authors:[]),text:"Earlier review")
        template.tags.append(["p",a.publicKey]); let selfRumor = SocialRumor(template:template,pubkey:a.publicKey)
        template.tags.removeAll{$0.first == "p"}; template.tags.append(["p",b.publicKey]); let bRumor = SocialRumor(template:template,pubkey:a.publicKey)
        try social.config.set(collection:"publications",key:"review:legacy",value:["key":"review:legacy","at":1,"rumorIds":[selfRumor.id,bRumor.id],"audience":["kind":"group","groupId":"family"]])
        social.ingest(received(selfRumor))
        let reply = try SocialEvents.reply(ref:ref,parentId:bRumor.id,parentAuthor:a.publicKey,text:"Legacy thread reply")
        let returned = try SocialGiftWrap.unwrap(SocialGiftWrap.wrap(template:reply,author:b,recipient:a.publicKey),identity:a)
        social.ingest(received(returned))
        XCTAssertEqual(social.replies(to:try XCTUnwrap(social.local.feed.first{$0.id == selfRumor.id})).count,1)
    }

    func testUnfollowCancelsPriorPrivateQueueBeforePublishingNewFollowList() async throws {
        let a = try identity(1), b = try identity(2), social = try model(try identity(1)); inboxes(social,[a,b])
        social.local.follows = try a.sign(kind:3,tags:[["p",b.publicKey]],content:"")
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"c",count:64)),book:.init(title:"Private review",authors:[]),text:"Must not be sent after unfollow")
        try await social.enqueue(template,audience:"follows",key:"review:old",label:"Queued review")
        let log = ModelDeliveryLog(); social.publisherOverride = { event,_,_ in await log.record(event); return "ok" }; social.deferDelivery = false
        try await social.follow(b.npub,enabled:false)
        let sent = await log.all()
        XCTAssertTrue(social.follows.isEmpty)
        XCTAssertFalse(sent.contains{$0.kind == 1059})
        XCTAssertTrue(sent.contains{$0.kind == 3})
        let finalQueue = try await social.queue().items(); XCTAssertEqual(finalQueue.first{$0.key == "review:old"}?.cancelled,true)
    }

    func testCorruptConfigAndLocalStatePreservedAndDisableActualModelPublishing() async throws {
        for corruptConfig in [true,false] {
            let a = try identity(1), social = try model(try identity(1))
            let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"d",count:64)),book:.init(title:"Public draft",authors:[]),text:"No accidental publishing")
            try await social.enqueue(template,audience:"public",key:"review:pending",label:"Pending public review")
            let file = corruptConfig ? social.configPath : social.path
            let corrupt = Data("preserve this recovery evidence".utf8); try corrupt.write(to:file)
            let reopened = SocialModel(library:social.library)
            let log = ModelDeliveryLog(); reopened.publisherOverride = { event,_,_ in await log.record(event); return "ok" }
            do { try await reopened.flush(); XCTFail("Corrupt sharing state must disable outgoing work") } catch {}
            XCTAssertThrowsError(try reopened.signer())
            XCTAssertThrowsError(try reopened.save())
            XCTAssertEqual(try Data(contentsOf:file),corrupt)
            let sent = await log.all(); XCTAssertTrue(sent.isEmpty)
            XCTAssertEqual(reopened.account,a.publicKey)
        }
    }

    func testMissingCurrentPublicationRevisionAndChangedOriginCannotPublish() async throws {
        let a = try identity(1), social = try model(try identity(1),workspace:true)
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"e",count:64)),book:.init(title:"Public draft",authors:[]),text:"Held without policy")
        try await social.enqueue(template,audience:"public",key:"review:pending",label:"Pending public review")
        social.config = SocialConfig(); try social.save()
        let log = ModelDeliveryLog(); social.publisherOverride = { event,_,_ in await log.record(event); return "ok" }; social.deferDelivery = false
        try await social.flush()
        let sent = await log.all(); XCTAssertTrue(sent.isEmpty)
        let queue = try await social.queue().items(); XCTAssertEqual(queue.first?.cancelled,true)
        let bytes = try Data(contentsOf:social.path)
        social.library.disk.origin = "https://different.fixture.invalid"
        XCTAssertThrowsError(try social.saveRelays(["wss://new.fixture.invalid"]))
        do { try await social.flush(); XCTFail("An old model may not send using a replacement origin") } catch {}
        XCTAssertEqual(try Data(contentsOf:social.path),bytes)
        XCTAssertEqual(social.account,a.publicKey)
    }
    func testLinkFileAndCoverRevocationUseExactPublicationKeysAndSyncImmediately() async throws {
        for mode in ["link","public","cover"] {
            let social = try model(try identity(1),workspace:true)
            let suffix = UUID().uuidString.lowercased()
            let id = mode == "link" ? "link-"+suffix : suffix
            let key = mode == "link" ? "link:"+suffix : mode == "cover" ? "highlight:"+suffix : "file:"+suffix
            let object = "11111111-1111-4111-8111-111111111111"
            let copy = ShareCopy(id:id,mode:mode,bookHash:String(repeating:"a",count:64),title:"Permitted fixture",objectID:object,publicationKey:mode == "cover" ? key : nil)
            social.local.copies = [copy]
            let eventID = String(repeating:"b",count:64)
            try social.config.set(collection:"publications",key:key,value:["key":key,"at":1,"objectId":object,"publicEventIds":mode == "link" ? [] : [eventID],"rumorIds":[String](),"audience":["kind":"public"],"linkUrl":"https://fixture.invalid/"+String(repeating:"a",count:64)])
            let offline = social.library.directory.appendingPathComponent("preserved-offline.epub")
            let downloaded = Data("already downloaded copy".utf8); try downloaded.write(to:offline)
            var revoked: [String] = []; var syncs = 0
            social.revokeCopyOverride = { object,_ in revoked.append(object) }
            social.configSyncOverride = { syncs += 1 }
            try await social.revoke(copy)
            XCTAssertEqual(Set(revoked),[object]); XCTAssertEqual(syncs,1)
            XCTAssertEqual(social.config.map(collection:"publications")[key]?.object["withdrawn"],.bool(true))
            XCTAssertEqual(social.local.copies.first?.revoked,true)
            XCTAssertEqual(try Data(contentsOf:offline),downloaded,"Revocation must preserve downloaded bytes")
            let queue = try await social.queue().items()
            if mode == "link" { XCTAssertTrue(queue.isEmpty,"Link-only revocation must not create a relay post") }
            else { XCTAssertTrue(queue.flatMap(\.deliveries).contains{$0.event.kind == 5 && $0.event.tags.contains(["e",eventID])}) }
        }
    }

    func testDiscoveryReadsOptedInReadersAndExcludesWithdrawnVersionsWithoutPublishing() async throws {
        let a = try identity(1), b = try identity(2), c = try identity(3), social = try model(try identity(1))
        let now = Int(Date().timeIntervalSince1970), d = "org.wingman.alexandria.reader.v1"
        let activeB = try b.sign(kind:30078,tags:[["d",d],["t","alexandria-reader"]],content:"{\"v\":1,\"name\":\"Withdrawn reader\"}",time:now-10)
        let withdrawnB = try b.sign(kind:30078,tags:[["d",d],["status","withdrawn"]],content:"{\"v\":1,\"withdrawn\":true}",time:now)
        let activeC = try c.sign(kind:30078,tags:[["d",d],["t","alexandria-reader"]],content:"{\"v\":1,\"name\":\"Opted-in reader\"}",time:now)
        let own = try a.sign(kind:30078,tags:[["d",d]],content:"{\"v\":1,\"name\":\"Me\"}",time:now)
        social.queryOverride = { filter in XCTAssertEqual(filter["#d"] as? [String],[d]); return [activeB,withdrawnB,activeC,own] }
        try await social.discoverReaders()
        XCTAssertEqual(social.discoveredReaders.map(\.id),[c.publicKey])
        XCTAssertEqual(social.discoveredReaders.first?.name,"Opted-in reader")
        let queue = try await social.queue().items(); XCTAssertTrue(queue.isEmpty)
    }

    func testRecoveryArchivesAllOriginalBytesAndNeverReplaysPublicQueueOrTouchesPrivateLibrary() async throws {
        let social = try model(try identity(1))
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"f",count:64)),book:.init(title:"Public pending",authors:[]),text:"Must never replay")
        try await social.enqueue(template,audience:"public",key:"review:pending",label:"Pending public review")
        let privateFile = social.library.directory.appendingPathComponent("private-offline.epub")
        let privateBytes = Data("downloaded user book preserved".utf8); try privateBytes.write(to:privateFile)
        let damaged = Data("damaged config recovery evidence".utf8); try damaged.write(to:social.configPath)
        let originals = [social.path,social.configPath,social.path.deletingLastPathComponent().appendingPathComponent("social-outbox.json")]
        var expected: [String:Data] = [:]; for file in originals { expected[file.lastPathComponent] = try Data(contentsOf:file) }
        let reopened = SocialModel(library:social.library)
        XCTAssertNil(reopened.outbox)
        try reopened.recoverSharing()
        XCTAssertEqual(reopened.recoveryFiles.count,3)
        for file in reopened.recoveryFiles { XCTAssertEqual(try Data(contentsOf:file),expected[file.lastPathComponent]) }
        let queue = try await reopened.queue().items(); XCTAssertTrue(queue.isEmpty)
        let log = ModelDeliveryLog(); reopened.publisherOverride = { event,_,_ in await log.record(event); return "ok" }
        try await reopened.flush()
        let sent = await log.all(); XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(try Data(contentsOf:privateFile),privateBytes)
        XCTAssertTrue(reopened.config.map(collection:"publications").isEmpty)
    }

    func testConfirmedLocalDeliverySummarySurvivesPruningAndRelaunch() async throws {
        let social = try model(try identity(1))
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"a",count:64)),book:.init(title:"Public review",authors:[]),text:"Confirmed local share")
        try await social.enqueue(template,audience:"public",key:"review:confirmed",label:"Review")
        social.publisherOverride = { _,_,_ in "ok" }; social.deferDelivery = false
        try await social.flush()
        let item = try XCTUnwrap(social.local.feed.first)
        XCTAssertEqual(social.deliveryLabel(item),"Accepted for 1 of 1 deliveries")
        try await social.pruneOutbox()
        XCTAssertTrue(social.outboxItems.isEmpty)
        XCTAssertEqual(social.deliveryLabel(item),"Accepted for 1 of 1 deliveries")
        let reopened = SocialModel(library:social.library)
        XCTAssertEqual(reopened.deliveryLabel(item),"Accepted for 1 of 1 deliveries")
        let summary = try XCTUnwrap(reopened.local.deliveryHistory["review:confirmed"])
        XCTAssertEqual(summary.accepted,1); XCTAssertEqual(summary.total,1)
    }

    func testOlderLocalStateDecodesNewFieldsWithDefaultsWithoutLosingExistingHistory() throws {
        let json = Data("{\"relays\":[\"wss://fixture.invalid\"],\"seen\":[\"old-wrap\"],\"policies\":{\"review:old\":\"follows\"}}".utf8)
        let local = try JSONDecoder().decode(SocialLocalDisk.self,from:json)
        XCTAssertEqual(local.seen,["old-wrap"]); XCTAssertEqual(local.policies["review:old"],"follows")
        XCTAssertTrue(local.deliveryHistory.isEmpty); XCTAssertTrue(local.uploads.isEmpty)
        XCTAssertEqual(local.relays,["wss://fixture.invalid"])
    }

    func testCorruptUploadPayloadSizeIsRejectedBeforeAnyRetryNetworkWork() async throws {
        let a = try identity(1), b = try identity(2), social = try model(try identity(1),workspace:true)
        inboxes(social,[a,b]); social.local.groups = [.init(id:"family",name:"Family",members:[b.publicKey],updatedAt:1)]
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub")))
        let book = Book(id:SHA256Hex.of(bytes),title:"Permitted fixture",authors:[])
        social.library.disk.books = [book]; try bytes.write(to:social.library.file(book))
        var calls = 0
        social.publishCopyOverride = { _,_,_ in calls += 1; throw AlexandriaError.invalid("Offline fixture") }
        do { try await social.shareBook(book,mode:"encrypted",audience:"family",confirmed:true); XCTFail("Expected offline fixture") } catch {}
        XCTAssertEqual(calls,1)
        let id = try XCTUnwrap(social.local.uploads.keys.first)
        let handle = try FileHandle(forWritingTo:social.payloadURL(id)); try handle.seekToEnd(); try handle.write(contentsOf:Data([0])); try handle.close()
        do { try await social.continueShare(id); XCTFail("Changed payload must be refused") } catch {}
        XCTAssertEqual(calls,1,"Corrupt payload must be rejected before storage or relay work")
    }

    func testMissingLocalStateWithRetainedGroupQueuePreservesOriginalsAndDisablesSending() async throws {
        let a = try identity(1), b = try identity(2), c = try identity(3), social = try model(try identity(1)); inboxes(social,[a,b,c])
        social.local.follows = try a.sign(kind:3,tags:[["p",b.publicKey]],content:"")
        social.local.groups = [.init(id:"family",name:"Family",members:[b.publicKey,c.publicKey],updatedAt:1)]
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"a",count:64)),book:.init(title:"Private group review",authors:[]),text:"Never authorize from unrelated follows")
        try await social.enqueue(template,audience:"family",key:"review:binding",label:"Queued review")
        social.local.groups[0].members = [c.publicKey]; try social.save()
        XCTAssertTrue(social.follows.contains(b.publicKey))
        let queueFile = social.path.deletingLastPathComponent().appendingPathComponent("social-outbox.json")
        let queueBytes = try Data(contentsOf:queueFile), configBytes = try Data(contentsOf:social.configPath)
        try FileManager.default.removeItem(at:social.path)
        let reopened = SocialModel(library:social.library)
        let log = ModelDeliveryLog(); reopened.publisherOverride = { event,_,_ in await log.record(event); return "ok" }; reopened.followsLoaded = true
        XCTAssertNil(reopened.outbox)
        do { try await reopened.flush(); XCTFail("Missing local binding state must fail closed") } catch {}
        do { try await reopened.syncConfig(); XCTFail("Refresh may not replace missing companion state") } catch {}
        let sent = await log.all(); XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(try Data(contentsOf:queueFile),queueBytes); XCTAssertEqual(try Data(contentsOf:social.configPath),configBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:social.path.path))
    }

    func testOmittedPoliciesInValidLocalJSONNeverFallsBackToGlobalFollowsForKeyedPrivateItem() async throws {
        let a = try identity(1), b = try identity(2), c = try identity(3), social = try model(try identity(1)); inboxes(social,[a,b,c])
        social.local.follows = try a.sign(kind:3,tags:[["p",b.publicKey]],content:"")
        social.local.groups = [.init(id:"family",name:"Family",members:[b.publicKey,c.publicKey],updatedAt:1)]
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"b",count:64)),book:.init(title:"Private group review",authors:[]),text:"Held without original item binding")
        try await social.enqueue(template,audience:"family",key:"review:binding",label:"Queued review")
        social.local.groups[0].members = [c.publicKey]; try social.save()
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:social.path)) as? [String:Any]); legacy.removeValue(forKey:"policies")
        try JSONSerialization.data(withJSONObject:legacy).write(to:social.path)
        let reopened = SocialModel(library:social.library); reopened.followsLoaded = true
        XCTAssertTrue(reopened.follows.contains(b.publicKey)); XCTAssertTrue(reopened.local.policies.isEmpty)
        let log = ModelDeliveryLog(); reopened.publisherOverride = { event,_,_ in await log.record(event); return "ok" }
        try await reopened.flush()
        let sent = await log.all(); XCTAssertTrue(sent.isEmpty,"Unrelated global follow membership cannot authorize old group content")
        let held = try await reopened.queue().items()
        XCTAssertEqual(held.first?.delivered,0); XCTAssertNotNil(held.first?.holdReason)
        XCTAssertEqual(held.first?.attempts,0,"Missing audience proof is a hold, not an attempted send")
    }

    func testMissingConfigWithRetainedPublicQueuePreservesRecoveryDataBeforeRefresh() async throws {
        let social = try model(try identity(1))
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"c",count:64)),book:.init(title:"Pending public review",authors:[]),text:"No publication without original configuration")
        try await social.enqueue(template,audience:"public",key:"review:missing-config",label:"Pending public review")
        let queueFile = social.path.deletingLastPathComponent().appendingPathComponent("social-outbox.json")
        let queueBytes = try Data(contentsOf:queueFile), localBytes = try Data(contentsOf:social.path)
        try FileManager.default.removeItem(at:social.configPath)
        let reopened = SocialModel(library:social.library)
        var queried = false; reopened.queryOverride = { _ in queried = true; return [] }
        do { try await reopened.refresh(); XCTFail("Missing config must require recovery before refresh") } catch {}
        XCTAssertFalse(queried); XCTAssertNil(reopened.outbox)
        XCTAssertThrowsError(try reopened.save())
        XCTAssertEqual(try Data(contentsOf:queueFile),queueBytes); XCTAssertEqual(try Data(contentsOf:social.path),localBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:social.configPath.path))
    }

    func testUnusedEmptyQueueCanReopenWithoutSpuriousRecovery() throws {
        let social = try model(try identity(1))
        let reopened = SocialModel(library:social.library)
        XCTAssertNotNil(reopened.outbox)
        XCTAssertNil(reopened.error)
    }

    func testConflictingLocalPolicyCannotReplaceOriginalSealedGroupAudienceWithFollows() async throws {
        let a = try identity(1), b = try identity(2), c = try identity(3), social = try model(try identity(1)); inboxes(social,[a,b,c])
        social.local.follows = try a.sign(kind:3,tags:[["p",b.publicKey]],content:"")
        social.local.groups = [.init(id:"family",name:"Family",members:[b.publicKey,c.publicKey],updatedAt:1)]
        let template = try SocialEvents.review(ref:SocialBookReference(sha256:String(repeating:"d",count:64)),book:.init(title:"Group-only metadata",authors:[]),text:"Original source authority must match")
        try await social.enqueue(template,audience:"family",key:"review:bound",label:"Group review")
        social.local.groups[0].members = [c.publicKey]; social.local.policies["review:bound"] = "follows"; try social.save()
        let log = ModelDeliveryLog(); social.publisherOverride = { event,_,_ in await log.record(event); return "ok" }; social.deferDelivery = false
        try await social.flush()
        let sent = await log.all(); XCTAssertTrue(sent.isEmpty)
        let queue = try await social.queue().items(); XCTAssertNotNil(queue.first?.holdReason)
        XCTAssertEqual(queue.first?.attempts,0)
    }

}

extension SocialModelTests {
    func testInboxPagesAcrossByteCapAndTimestampTies() async throws {
        let reader = try identity(1)
        let social = try model(reader)
        let boundary = try reader.sign(kind:1059,tags:[["p",reader.publicKey]],content:"fixture")
        social.local.seen = [boundary.id]
        var cursors = [Int]()
        try await social.readInbox(identity:reader) { filter in
            cursors.append(filter["until"] as? Int ?? 0)
            return cursors.count <= 2 ? ([boundary],true) : ([],false)
        }
        XCTAssertEqual(cursors,[0,boundary.created_at,boundary.created_at-1])
        XCTAssertEqual(social.local.inboxTruncated,true)
    }

    func testCollectionShelfLimitAppliesPerEPUB() {
        func plan(_ files: [String:[String]]) -> CollectionPlan {
            CollectionPlan(id:UUID().uuidString,scope:"library",recipients:["reader"],files:files)
        }
        let names = (1...100).map { "Shelf \($0)" }
        XCTAssertNoThrow(try plan(["a":names, "b":["Extra"]]).validateFiles())
        XCTAssertThrowsError(try plan(["a":[], "b":names + ["Extra"]]).validateFiles())
        XCTAssertThrowsError(try plan(["a":names, "b":[" "]]).validateFiles())
        XCTAssertThrowsError(try plan([:]).validateFiles())
    }

    func testBatchBoundsBeforeUpload() throws {
        XCTAssertNoThrow(try EPUBBatch.validate(count:500,names:Array(repeating:String(repeating:"😀",count:40),count:100)))
        XCTAssertThrowsError(try EPUBBatch.validate(count:501,names:[]))
        XCTAssertThrowsError(try EPUBBatch.validate(count:1,names:Array(repeating:"A",count:101)))
        XCTAssertThrowsError(try EPUBBatch.validate(count:1,names:[String(repeating:"😀",count:41)]))
    }

    func testAndroidBatchOfflineResumeAndPrivateShelfIsolation() async throws {
        let a = try identity(1), b = try identity(2), c = try identity(3)
        let sender = try model(a,workspace:true)
        let bytes = try Data(contentsOf:XCTUnwrap(Bundle(for:Self.self).url(forResource:"pride-and-prejudice-sample",withExtension:"epub")))
        let book = Book(id:SHA256Hex.of(bytes),title:"Fixture",authors:[])
        sender.library.disk.books = [book]
        try bytes.write(to:sender.library.file(book))
        sender.local.follows = try a.sign(kind:3,tags:[["p",b.publicKey],["p",c.publicKey]],content:"")
        let wire = [["alexandria-batch","22222222-2222-4222-8222-222222222222","library","2"],["alexandria-shelf","Weekend"]]
        let batch = try XCTUnwrap(EPUBBatch.parse(wire))
        sender.publishCopyOverride = { _,_,_ in throw URLError(.notConnectedToInternet) }
        do {
            let plan = CollectionPlan(id:batch.id,scope:batch.scope,recipients:[b.publicKey],files:[book.id:batch.shelves,String(repeating:"f",count:64):[]])
            try await sender.sendCollection(plan)
            XCTFail("Offline")
        } catch { XCTAssertEqual(sender.local.uploads.count,1) }
        let resumed = SocialModel(library:sender.library)
        let interrupted = try XCTUnwrap(resumed.local.unfinishedCollection)
        XCTAssertEqual(interrupted.files.count,2)
        resumed.configSyncOverride = {}
        resumed.followsLoaded = true
        resumed.deferDelivery = true
        inboxes(resumed,[a,b,c])
        var encrypted = Data()
        resumed.publishCopyOverride = { data,_,_ in
            encrypted = data
            return ("11111111-1111-4111-8111-111111111111","https://fixture.invalid/"+SHA256Hex.of(data))
        }
        try await resumed.resumeUploads()
        do { try await resumed.sendCollection(interrupted); XCTFail("Missing file") }
        catch { XCTAssertEqual(resumed.local.uploads.count,1) }
        let queued = try await resumed.queue().items()
        let deliveries = try XCTUnwrap(queued.first).deliveries
        XCTAssertFalse(deliveries.contains { $0.recipient == c.publicKey })
        let event = try XCTUnwrap(deliveries.first { $0.recipient == b.publicKey }).event
        let rumor = try SocialGiftWrap.unwrap(event,identity:b)
        XCTAssertEqual(rumor.tags.filter { $0.first?.hasPrefix("alexandria-") == true },wire)
        let key = try XCTUnwrap(rumor.tag("decryption-key").flatMap(Data.init(hex:)))
        let nonce = try XCTUnwrap(rumor.tag("decryption-nonce").flatMap(Data.init(hex:)))
        XCTAssertEqual(try SharedEPUB.decrypt(encrypted,key:key,nonce:nonce),bytes)
        let recipient = try model(b,workspace:true)
        let item = received(rumor)
        recipient.ingest(item)
        var duplicate = item
        duplicate.id = String(repeating:"a",count:64)
        recipient.ingest(duplicate)
        XCTAssertEqual(recipient.receivedCollections.first?.count,1)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        recipient.library.transferSession = URLSession(configuration:configuration)
        defer { recipient.library.transferSession.invalidateAndCancel(); FixtureProtocol.handler = nil }
        let object = "33333333-3333-4333-8333-333333333333"
        var registered = false, downloads = 0, uploads = 0
        FixtureProtocol.handler = { request in
            let path = request.url!.path
            func ok(_ json: [String:Any]) throws -> (Int,Data) { (200,try JSONSerialization.data(withJSONObject:json)) }
            if path == "/" + SHA256Hex.of(encrypted) { downloads += 1; return (200,encrypted) }
            if path.hasSuffix("/rows") {
                XCTAssertEqual(request.value(forHTTPHeaderField:"x-flightdeck-pg-app-npub"),b.npub)
                if request.httpMethod == "POST" { registered = true; return try ok([:]) }
                let row: [String:Any] = ["row_id":b.publicKey+"."+book.id,"owner_npub":b.npub,"visibility":"private","data":["v":1,"sha256":book.id,"storage_object_id":object,"size_bytes":bytes.count,"title":"Fixture","authors":["Author"]]]
                return try ok(["rows":registered ? [row] : []])
            }
            if path.hasSuffix("/prepare") { return try ok(["object_id":object,"upload_url":"https://fixture.invalid/blob","is_public":false]) }
            if path == "/blob" { uploads += 1; return try ok([:]) }
            return try ok(["object_id":object,"sha256_hex":book.id,"size_bytes":bytes.count,"completed_at":"2026-01-01T00:00:00.000Z"])
        }
        try await recipient.acceptFiles([item],cloud:false)
        XCTAssertFalse(registered)
        try await recipient.saveShelf(name:"Weekend",audience:"private")
        for _ in 0..<2 { try await recipient.acceptFiles([item],cloud:true) }
        XCTAssertTrue(registered)
        XCTAssertEqual(downloads,1)
        XCTAssertEqual(uploads,1)
        XCTAssertEqual(recipient.config.map(collection:"shelves").count,2)
        recipient.ingest(.init(id:"delete",author:a.publicKey,kind:5,tags:[["e",item.id],["e",duplicate.id]],content:"",at:item.at,encrypted:true))
        XCTAssertTrue(recipient.receivedCollections.isEmpty)
        XCTAssertEqual(try Data(contentsOf:recipient.library.file(book)),bytes)
        XCTAssertEqual(recipient.config.map(collection:"shelves").count,2)
    }
}

extension SocialModelTests {
    func testLegacyFileBehindFullPageOfSeenEvents() async throws {
        let reader = try identity(1), author = try identity(2)
        let social = try model(reader)
        let hash = String(repeating:"a",count:64)
        let template = try SocialEvents.privateFile(recipient:reader.publicKey,url:"https://fixture.invalid/"+hash,keyHex:hash,nonceHex:String(hash.prefix(24)),cipherSHA:hash,plainSHA:hash,size:3,book:SocialBook(title:"Legacy",authors:[],isbn:nil))
        let legacy = try SocialGiftWrap.wrap(template:template,author:author,recipient:reader.publicKey)
        let page = (0..<500).map { index in
            NostrEvent(id:String(index),pubkey:author.publicKey,created_at:legacy.created_at+index+1,kind:1059,tags:[],content:"seen",sig:"")
        }
        social.local.seen = page.map(\.id)
        try await social.readInbox(identity:reader) { filter in
            if let until = filter["until"] as? Int {
                XCTAssertEqual(until,legacy.created_at+1)
                return ([page[0],legacy],false)
            }
            return (page,true)
        }
        XCTAssertEqual(social.receivedCollections.count,1)
        XCTAssertNil(social.receivedCollections.first?.first?.batch)
        XCTAssertEqual(social.receivedCollections.first?.first?.title,"Legacy")
    }
}

extension SocialModelTests {
    func testPeopleReadOnlySearchAndOfflineIsolation() async throws {
        let owner = try identity(1), first = try identity(2), second = try identity(3)
        let social = try model(owner)
        social.followsLoaded = false
        let list = try owner.sign(kind:3,tags:[first,second,first,owner].map { ["p",$0.publicKey] },content:"")
        let profile = try first.sign(kind:0,tags:[],content:#"{"display_name":"  Sam ","name":"other"}"#)
        let fallback = try second.sign(kind:0,tags:[],content:#"{"display_name":"\u202e","name":"Sam"}"#)
        social.queryOverride = { filter in
            (filter["kinds"] as? [Int]) == [3] ? [list] : [profile,fallback]
        }
        await social.loadPeople()
        XCTAssertFalse(social.followsLoaded)
        XCTAssertEqual(social.matchingFollows("sa"),[first.publicKey,second.publicKey].sorted())
        XCTAssertEqual(social.matchingFollows(first.npub),[first.publicKey])
        let offline = SocialModel(library:social.library)
        XCTAssertEqual(offline.readerName(first.publicKey),"Sam")
        social.library.identity = second
        XCTAssertTrue(SocialModel(library:social.library).local.profiles.isEmpty)
    }
}

extension SocialModelTests {
    func testProfileOrderingScopeAndMissingMetadata() async throws {
        let owner = try identity(1), reader = try identity(2), outsider = try identity(3)
        let social = try model(owner,workspace:true)
        social.local.pendingFollows = [reader.publicKey,"invalid"]
        let recent = try reader.sign(kind:0,tags:[],content:#"{"name":"Current"}"#,time:20)
        let old = try reader.sign(kind:0,tags:[],content:#"{"name":"Old"}"#,time:10)
        let malformed = try reader.sign(kind:0,tags:[],content:"invalid",time:30)
        let unrelated = try outsider.sign(kind:0,tags:[],content:#"{"name":"Other"}"#)
        social.queryOverride = { filter in
            XCTAssertEqual(filter["authors"] as? [String],[reader.publicKey])
            return [recent,old,unrelated,malformed]
        }
        await social.loadPeople()
        XCTAssertEqual(social.readerName(reader.publicKey),"Current")
        XCTAssertNil(social.local.profiles[outsider.publicKey])
        social.queryOverride = { _ in [old] }
        await social.loadPeople()
        XCTAssertEqual(social.readerName(reader.publicKey),"Current")
        social.library.disk.workspace = nil
        let offline = SocialModel(library:social.library)
        XCTAssertEqual(offline.readerName(reader.publicKey),"Unnamed reader")
        XCTAssertTrue(offline.matchingFollows("").isEmpty)
    }
}

extension SocialModelTests {
    func testPeople905FollowsAfterMiddleBatchFailure() async throws {
        let owner = try identity(1), last = try identity(2)
        let social = try model(owner,workspace:true)
        let keys = (1...904).map { String(format:"%064d",$0) } + [last.publicKey]
        social.local.follows = try owner.sign(kind:3,tags:keys.map { ["p",$0] },content:"")
        let profile = try last.sign(kind:0,tags:[],content:#"{"name":"Last reader"}"#)
        var batches = [[String]]()
        social.queryOverride = { filter in
            XCTAssertEqual(filter["kinds"] as? [Int],[0])
            let authors = try XCTUnwrap(filter["authors"] as? [String])
            batches.append(authors)
            if batches.count == 3 { throw URLError(.timedOut) }
            return authors.contains(last.publicKey) ? [profile] : []
        }

        await social.loadPeople()

        XCTAssertEqual(batches.map(\.count),[200,200,200,200,105])
        XCTAssertEqual(batches.last?.last,last.publicKey)
        XCTAssertEqual(social.matchingFollows("").count,905)
        XCTAssertEqual(social.matchingFollows("Last reader"),[last.publicKey])
        XCTAssertEqual(social.matchingFollows(last.npub),[last.publicKey])
    }
}
