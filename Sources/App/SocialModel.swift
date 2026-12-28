import Foundation
import SwiftUI
import UIKit
import ImageIO

struct SocialFeedItem: Codable, Identifiable {
    var id: String; var author: String; var kind: Int; var tags: [[String]]; var content: String; var at: Int; var encrypted: Bool
    func tag(_ name: String) -> String? { tags.first { $0.count > 1 && $0[0] == name }?[1] }
    var title: String { tag("title") ?? tag("d")?.replacingOccurrences(of:"org.wingman.alexandria.",with:"") ?? (kind == 15 ? "Shared EPUB" : "Book discussion") }
}
struct SocialLocalDisk: Codable {
    var relays = ["wss://relay.primal.net"]
    var copies: [ShareCopy] = []
    var feed: [SocialFeedItem] = []
    var seen: [String] = []
    var pendingFollows: [String]?
    var profiles = [String:FollowProfile]()
    var follows: NostrEvent?
    var inbox: NostrEvent?
    var groups: [SocialGroupRecord] = []
    var tombstones: [String:String] = [:]
    var deletedAddresses: [String:Int] = [:]
    var policies: [String:String] = [:]
    var directRecipients: [String:[String]] = [:]
    var signedTimes: [String:Int] = [:]
    var uploads: [String:SocialUploadAttempt] = [:]
    var unfinishedCollection: CollectionPlan?
    var inboxTruncated: Bool?
    var importedShelves: [String:String] = [:]
    var deliveryHistory: [String:SocialDeliverySummary] = [:]
    init() {}
    enum CodingKeys: String,CodingKey { case profiles,unfinishedCollection,inboxTruncated,importedShelves,relays,copies,feed,seen,pendingFollows,follows,inbox,groups,tombstones,deletedAddresses,policies,directRecipients,signedTimes,uploads,deliveryHistory }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        relays = try c.decodeIfPresent([String].self,forKey:.relays) ?? ["wss://relay.primal.net"]
        copies = try c.decodeIfPresent([ShareCopy].self,forKey:.copies) ?? []
        feed = try c.decodeIfPresent([SocialFeedItem].self,forKey:.feed) ?? []
        seen = try c.decodeIfPresent([String].self,forKey:.seen) ?? []
        pendingFollows = try c.decodeIfPresent([String].self,forKey:.pendingFollows)
        profiles = (try? c.decode([String:FollowProfile].self,forKey:.profiles)) ?? [:]
        follows = try c.decodeIfPresent(NostrEvent.self,forKey:.follows)
        inbox = try c.decodeIfPresent(NostrEvent.self,forKey:.inbox)
        groups = try c.decodeIfPresent([SocialGroupRecord].self,forKey:.groups) ?? []
        tombstones = try c.decodeIfPresent([String:String].self,forKey:.tombstones) ?? [:]
        deletedAddresses = try c.decodeIfPresent([String:Int].self,forKey:.deletedAddresses) ?? [:]
        policies = try c.decodeIfPresent([String:String].self,forKey:.policies) ?? [:]
        directRecipients = try c.decodeIfPresent([String:[String]].self,forKey:.directRecipients) ?? [:]
        signedTimes = try c.decodeIfPresent([String:Int].self,forKey:.signedTimes) ?? [:]
        uploads = try c.decodeIfPresent([String:SocialUploadAttempt].self,forKey:.uploads) ?? [:]
        unfinishedCollection = try c.decodeIfPresent(CollectionPlan.self,forKey:.unfinishedCollection)
        inboxTruncated = try c.decodeIfPresent(Bool.self,forKey:.inboxTruncated)
        importedShelves = try c.decodeIfPresent([String:String].self,forKey:.importedShelves) ?? [:]
        deliveryHistory = try c.decodeIfPresent([String:SocialDeliverySummary].self,forKey:.deliveryHistory) ?? [:]
    }
}
struct SocialDeliverySummary: Codable { var generation: Int64; var accepted: Int; var total: Int; var attempts: Int; var cancelled: Bool; var error: String? }
struct SocialUploadAttempt: Codable {
    var id: String
    var mode: String
    var audience: String
    var recipients: [String]
    var keyHex: String?
    var nonceHex: String?
    var payloadHash: String
    var plainSize: Int
    var batch: EPUBBatch?
    var phase = "Prepared on device"
    var cancelled = false
    var completed = false
    var error: String?
}
struct SocialReaderProfile: Identifiable { var id: String; var name: String; var at: Int }
struct SocialGroupRecord: Codable, Identifiable { var id: String; var name: String; var members: [String]; var updatedAt: Int64 }

@MainActor final class SocialModel: ObservableObject {
    private static var models: [String:SocialModel] = [:]
    static func shared(library: LibraryModel) -> SocialModel {
        let identityKey: String = library.identity?.publicKey ?? "guest"
        let workspaceKey: String = library.disk.workspace?.id ?? "offline"
        let keyParts: [String] = [library.directory.path,identityKey,library.disk.origin,workspaceKey]
        let key = keyParts.joined(separator:"|")
        if let existing = models[key], existing.library === library { return existing }
        let model = SocialModel(library:library); models[key] = model; return model
    }
    @Published var local: SocialLocalDisk
    @Published var status = "Sharing is optional. Nothing is public by default."
    @Published var error: String?
    @Published var busy = false
    @Published var uploadProgress: Double?
    @Published var activeUpload: String?
    private var operationTask: Task<Void,Never>?
    @Published var outboxItems: [SocialOutboxItem] = []
    @Published var discoveredReaders: [SocialReaderProfile] = []
    @Published var recoveryArchive: URL?
    @Published var recoveryFiles: [URL] = []
    let library: LibraryModel
    let relay = SocialRelay()
    private(set) var outbox: SocialOutbox?
    let account: String?
    let workspaceID: String?
    let origin: String
    let path: URL
    let configPath: URL
    @Published var config: SocialConfig
    @Published var followsLoaded = false
    var queryOverride: (([String:Any]) async throws -> [NostrEvent])?
    var publisherOverride: (@Sendable (NostrEvent,String,Identity) async throws -> String)?
    var deferDelivery = false
    var publishCopyOverride: ((Data,ShareCopy,Workspace) async throws -> (String,String))?
    var revokeCopyOverride: ((String,Workspace) async throws -> Void)?
    var configSyncOverride: (() async throws -> Void)?
    var follows: [String] {
        if let pending = local.pendingFollows { return pending }
        guard let event = local.follows else { return [] }
        return event.tags.filter { $0.count > 1 && $0[0] == "p" }.map { $0[1] }
    }
    init(library: LibraryModel) {
        self.library = library
        account = library.identity?.publicKey; workspaceID = library.disk.workspace?.id; origin = library.disk.origin
        let identityKey: String = library.identity?.publicKey ?? "guest"
        let workspaceKey: String = library.disk.workspace?.id ?? "offline"
        let selectedOrigin: String = library.disk.origin
        let scopeParts: [String] = [identityKey,selectedOrigin,workspaceKey]
        let scope = SHA256Hex.of(scopeParts.joined(separator:"|"))
        let directory = library.directory.appendingPathComponent("social",isDirectory:true).appendingPathComponent(scope,isDirectory:true)
        try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        path = directory.appendingPathComponent("local.json")
        configPath = directory.appendingPathComponent("config.json")
        var loadedConfig = SocialConfig(), loadedLocal = SocialLocalDisk()
        var loadError: String?
        do {
            let queueExists = FileManager.default.fileExists(atPath:directory.appendingPathComponent("social-outbox.json").path)
            let localExists = FileManager.default.fileExists(atPath:path.path)
            let configExists = FileManager.default.fileExists(atPath:configPath.path)
            if queueExists && (!localExists || !configExists) {
                let queueFile = directory.appendingPathComponent("social-outbox.json")
                let size = try queueFile.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
                guard size <= 32*1024*1024 else { throw AlexandriaError.invalid("Saved sharing queue exceeds its size limit; recovery is required") }
                let savedItems = try JSONDecoder().decode([SocialOutboxItem].self,from:Data(contentsOf:queueFile))
                guard savedItems.isEmpty else { throw AlexandriaError.invalid("Saved sharing queue has missing companion state. Recovery is required before publishing or refreshing; the remaining originals are preserved.") }
            }
            loadedConfig = FileManager.default.fileExists(atPath:configPath.path) ? try SocialConfig(data:Data(contentsOf:configPath)) : SocialConfig()
            loadedLocal = FileManager.default.fileExists(atPath:path.path) ? try JSONDecoder().decode(SocialLocalDisk.self,from:Data(contentsOf:path)) : SocialLocalDisk()
            loadError = nil
        } catch {
            loadedConfig = SocialConfig(); loadedLocal = SocialLocalDisk(); loadError = error.localizedDescription
        }
        config = loadedConfig; local = loadedLocal
        if let loadError { outbox = nil; self.error = "Saved sharing state could not be opened. It has been preserved, and sharing is disabled. " + loadError }
        else { do { outbox = try SocialOutbox(directory:directory) } catch { outbox = nil; self.error = "Saved outbox could not be opened; sharing is disabled to preserve it. " + error.localizedDescription } }
        if !FileManager.default.fileExists(atPath:path.path), let relays = library.disk.discoveredRelays, !relays.isEmpty { local.relays = relays }
    }
    func discoverReaders() async throws {
        let identity = try signer()
        let events = try await query(["kinds":[30078],"#d":["org.wingman.alexandria.reader.v1"],"limit":200])
        var newest: [String:NostrEvent] = [:]
        for event in events where event.kind == 30078 && Identity.verify(event) && event.created_at <= Int(Date().timeIntervalSince1970)+300 && event.tags.contains(["d","org.wingman.alexandria.reader.v1"]) {
            if let old = newest[event.pubkey], old.created_at > event.created_at || (old.created_at == event.created_at && old.id < event.id) { continue }
            newest[event.pubkey] = event
        }
        var profiles: [SocialReaderProfile] = []
        for event in newest.values where event.pubkey != identity.publicKey {
            guard !event.tags.contains(["status","withdrawn"]), event.content.utf8.count <= 16384,
                  let content = try? JSONSerialization.jsonObject(with:Data(event.content.utf8)) as? [String:Any],
                  content["v"] as? Int == 1, content["withdrawn"] == nil else { continue }
            profiles.append(.init(id:event.pubkey,name:String((content["name"] as? String ?? "Alexandria reader").prefix(80)),at:event.created_at))
        }
        try checkContext(); discoveredReaders = profiles.sorted{$0.at > $1.at}
        status = "Found \(profiles.count) opted-in readers on your relays. Searching does not publish or follow anyone."
    }
    /// Explicit recovery archives all original bytes before replacing only sharing state. It never replays the archive.
    func recoverSharing() throws {
        try checkContext()
        guard outbox == nil else { throw AlexandriaError.invalid("Recovery is available when saved sharing state cannot be opened") }
        let directory = path.deletingLastPathComponent()
        let files = [path,configPath,directory.appendingPathComponent("social-outbox.json")]
        let saved = try RecoveryArchive.preserve(files,under:directory.appendingPathComponent("recovery",isDirectory:true))
        // Empty replacement queue is written only after every original is verified in the protected archive.
        let empty = Data("[]".utf8)
        try empty.write(to:directory.appendingPathComponent("social-outbox.json"),options:[.atomic,.completeFileProtection])
        outbox = try SocialOutbox(directory:directory)
        local = SocialLocalDisk(); config = SocialConfig(); outboxItems = []; followsLoaded = false; discoveredReaders = []
        try save(); recoveryFiles = saved; recoveryArchive = saved.first?.deletingLastPathComponent(); error = nil
        status = "Sharing recovered. Archived queued items will never be sent automatically. Existing posts and public file copies may still need manual recovery or revocation; refresh to recover server bookkeeping. Your private library and reading state were preserved."
    }
    func save() throws { try checkContext(); guard outbox != nil else { throw AlexandriaError.invalid("Saved sharing data is unavailable and will not be overwritten") }; try JSONEncoder().encode(local).write(to:path,options:[.atomic,.completeFileProtection]); try config.data().write(to:configPath,options:[.atomic,.completeFileProtection]) }
    func run(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }; busy = true
        operationTask = Task { defer { busy = false; activeUpload = nil; uploadProgress = nil; operationTask = nil }; do { try checkContext(); try await action() } catch { self.error = error.localizedDescription } }
    }
    func checkContext() throws { guard library.identity?.publicKey == account, library.disk.workspace?.id == workspaceID, library.disk.origin == origin else { throw AlexandriaError.invalid("Account or workspace changed. Reopen Social to continue safely.") } }
    func queue() throws -> SocialOutbox { try checkContext(); guard let outbox else { throw AlexandriaError.invalid("Saved outbox is unavailable; sharing is disabled") }; return outbox }
    func signer() throws -> Identity { _ = try queue(); guard let identity = library.identity else { throw AlexandriaError.invalid("Sign in with your own identity in Settings") }; return identity }
    func checkedRelays() throws -> [String] {
        let relays = Array(Set(local.relays)).sorted()
        guard !relays.isEmpty, relays.count <= 8, relays.allSatisfy({ value in
            guard let url = URL(string:value) else { return false }; return url.scheme == "wss" && url.host != nil && url.user == nil && url.password == nil
        }) else { throw AlexandriaError.invalid("Enter 1–8 secure wss:// relays") }; return relays
    }
    func query(_ filter: [String:Any]) async throws -> [NostrEvent] {
        if let queryOverride { return try await queryOverride(filter) }
        var result: [NostrEvent] = []; var succeeded = false
        for url in try checkedRelays() {
            do { result += try await relay.query(relay:url,filter:filter,identity:signer(),timeout:12); succeeded = true }
            catch { status = "A relay could not be read: \(error.localizedDescription)" }
        }
        guard succeeded else { throw AlexandriaError.invalid("No relay could be read; retry when connected") }
        return result
    }
    func inboxRelays(_ recipient: String) async throws -> [String] {
        let events = try await query(["kinds":[10050],"authors":[recipient],"limit":10])
        guard let newest = events.filter({ $0.kind == 10050 && $0.pubkey == recipient && Identity.verify($0) }).max(by:{$0.created_at < $1.created_at}) else { throw AlexandriaError.invalid("Recipient has no NIP-17 inbox. Ask them to set up Sharing → Inbox first.") }
        let urls = newest.tags.filter { $0.count > 1 && $0[0] == "relay" }.map { $0[1] }.filter { URL(string:$0)?.scheme == "wss" }
        guard !urls.isEmpty, urls.count <= 8 else { throw AlexandriaError.invalid("Recipient has no supported secure inbox relay") }; return urls
    }
    func readInbox(identity: Identity, fetch: ([String:Any]) async throws -> (events:[NostrEvent],capped:Bool)) async throws {
        var filter: [String:Any] = ["kinds":[1059],"#p":[identity.publicKey],"limit":500]
        var seen = Set(local.seen)
        for _ in 0..<24 {
            try Task.checkCancellation()
            let page = try await fetch(filter)
            try checkContext()
            for wrap in page.events where seen.insert(wrap.id).inserted {
                guard let rumor = try? await SocialGiftWrap.unwrapAsync(wrap,identity:identity) else { continue }
                try checkContext()
                ingest(.init(id:rumor.id,author:rumor.pubkey,kind:rumor.kind,tags:rumor.tags,content:rumor.content,at:rumor.created_at,encrypted:true))
                local.seen.append(wrap.id)
            }
            guard page.capped else { return }
            guard let oldest = page.events.map(\.created_at).min(), oldest > 0 else { break }
            // Inclusive until recovers ties at the page boundary. A full second
            // cannot be subdivided by NIP-01, so flag that gap and keep paging.
            if let cursor = filter["until"] as? Int, oldest >= cursor {
                local.inboxTruncated = true
                filter["until"] = cursor - 1
            } else { filter["until"] = oldest }
        }
        local.inboxTruncated = true
    }

    func refresh() async throws {
        let identity = try signer()
        for copy in local.copies where copy.mode == "cover" && !copy.revoked && !copy.status.hasPrefix("Public cover") {
            if let object = copy.objectID, let workspace = library.disk.workspace {
                if let key = copy.publicationKey { try await queue().cancel(key:key) }
                try await revokeStorage(object,workspace:workspace); var changed = copy; changed.revoked = true; changed.status = "Interrupted cover attempt revoked"; replace(changed); try save()
            }
        }
        try await syncConfig()
        status = "Reading follows, groups and inbox…"
        let own = try await query(["kinds":[3,10050,30000],"authors":[identity.publicKey],"limit":250])
        try checkContext()
        for event in own {
            let coordinate = String(event.kind) + ":" + (event.tags.first(where:{$0.count > 1 && $0[0] == "d"})?[1] ?? "")
            if event.created_at <= Int(Date().timeIntervalSince1970)+300 { local.signedTimes[coordinate] = max(local.signedTimes[coordinate] ?? 0,event.created_at) }
        }
        if let latest = own.filter({$0.kind == 3 && $0.pubkey == identity.publicKey}).max(by:{$0.created_at < $1.created_at}), latest.created_at >= (local.follows?.created_at ?? 0) {
            if let pending = local.pendingFollows, Set(latest.tags.filter{$0.count > 1 && $0[0] == "p"}.map{$0[1]}) == Set(pending) { local.pendingFollows = nil }
            local.follows = latest
        }
        local.inbox = own.filter{$0.kind == 10050 && $0.pubkey == identity.publicKey}.max(by:{$0.created_at < $1.created_at})
        followsLoaded = true
        for event in own where event.kind == 30000 && event.pubkey == identity.publicKey {
            guard let d = event.tags.first(where:{$0.count > 1 && $0[0] == "d"})?[1], d.hasPrefix("alexandria-"),
                  let clear = try? await identity.decryptAsync(event.content,peer:nil),
                  let tags = try? JSONDecoder().decode([[String]].self,from:clear) else { continue }
            let id = String(d.dropFirst(11))
            if tags.isEmpty && config.map(collection:"groups")[id]?.object["deleted"] == .bool(true) { continue }
            let record = SocialGroupRecord(id:id,name:tags.first(where:{$0.count > 1 && $0[0] == "title"})?[1] ?? "Group",members:tags.filter{$0.count > 1 && $0[0] == "p"}.map{$0[1]},updatedAt:Int64(tags.first(where:{$0.count > 1 && $0[0] == "alexandria-updated"})?[1] ?? "") ?? Int64(event.created_at)*1000)
            if let index = local.groups.firstIndex(where:{$0.id == id}) { if local.groups[index].updatedAt < record.updatedAt { local.groups[index] = record } } else { local.groups.append(record) }
        }
        var authors = Array(Set(follows + [identity.publicKey])); authors = Array(authors.prefix(500))
        let events = try await query(["kinds":[30078,1111,1063,9802,5],"authors":authors,"limit":500])
        try checkContext()
        for event in events { if event.kind != 3 && event.kind != 10050 && event.kind != 30000 { ingest(event:event,encrypted:false) } }
        let inboxes = local.inbox?.tags.filter{$0.count > 1 && $0[0] == "relay"}.map{$0[1]} ?? []
        for url in inboxes.prefix(8) where URL(string:url)?.scheme == "wss" {
            try await readInbox(identity:identity) { filter in
                try await self.relay.queryPage(relay:url,filter:filter,identity:identity)
            }
        }
        local.seen = Array(local.seen.suffix(10000))
        var budget = 8*1024*1024; var bounded: [SocialFeedItem] = []
        for item in local.feed.sorted(by:{$0.at > $1.at}).prefix(1000) { let size = (try? JSONEncoder().encode(item).count) ?? Int.max; if size <= budget { budget -= size; bounded.append(item) } }
        if bounded.filter({$0.kind == 15}).count < local.feed.filter({$0.kind == 15}).count { local.inboxTruncated = true }
        local.feed = bounded
        try save(); try await flush(); try await resumeUploads()
        for (key,value) in config.map(collection:"publications") where value.object["retractPending"] == .bool(true) { try await withdraw(key:key) }
        status = "Updated. Relay acceptance confirms storage, not that a person has read an item."
    }
    func ingest(event: NostrEvent, encrypted: Bool) {
        guard Identity.verify(event) else { return }
        ingest(.init(id:event.id,author:event.pubkey,kind:event.kind,tags:event.tags,content:event.content,at:event.created_at,encrypted:encrypted))
    }
    func ingest(_ item: SocialFeedItem) {
        guard local.tombstones[item.author+":"+item.id] == nil, local.tombstones[item.id] != item.author, item.at <= Int(Date().timeIntervalSince1970)+300, item.content.utf8.count <= 192*1024, !local.feed.contains(where:{$0.id == item.id}) else { return }
        if item.kind == 5 {
            let ids = item.tags.filter{$0.count > 1 && $0[0] == "e"}.map{$0[1]}
            for id in ids { local.tombstones[item.author+":"+id] = item.author }
            for tag in item.tags where tag.count > 1 && tag[0] == "a" { let parts = tag[1].split(separator:":",maxSplits:2); if parts.count == 3 && String(parts[1]) == item.author { local.deletedAddresses[tag[1]] = max(local.deletedAddresses[tag[1]] ?? 0,item.at) } }
            local.feed.removeAll { entry in guard let d = entry.tag("d") else { return false }; return entry.author == item.author && entry.at <= (local.deletedAddresses[String(entry.kind)+":"+entry.author+":"+d] ?? 0) }; local.feed.removeAll { $0.author == item.author && ids.contains($0.id) }; return
        }
        if item.kind == 30078, let d = item.tag("d") {
            guard d.hasPrefix("org.wingman.alexandria."), item.at > (local.deletedAddresses[String(item.kind)+":"+item.author+":"+d] ?? 0) else { return }
            if local.feed.contains(where:{$0.author == item.author && $0.tag("d") == d && $0.at >= item.at}) { return }
            local.feed.removeAll{$0.author == item.author && $0.tag("d") == d}
        }
        local.feed.append(item)
    }
    func replyRootIDs(for item: SocialFeedItem) -> Set<String> {
        var aliases: Set<String> = [item.id]
        for value in config.map(collection:"publications").values {
            let ids = (value.object["rumorIds"]?.array.compactMap(\.string) ?? []) + (value.object["publicEventIds"]?.array.compactMap(\.string) ?? [])
            if ids.contains(item.id) { aliases.formUnion(ids) }
        }
        return aliases
    }
    func replies(to item: SocialFeedItem) -> [SocialFeedItem] {
        let aliases = replyRootIDs(for:item)
        return local.feed.filter{ $0.kind == 1111 && $0.tag("e").map(aliases.contains) == true }.sorted{$0.at < $1.at}
    }
    func visibleFeed() -> [SocialFeedItem] {
        local.feed.filter { item in
            if item.kind == 1111 && item.tags.contains(where:{$0.count >= 3 && $0[0] == "l" && $0[1] == "review" && $0[2] == "org.wingman.alexandria"}) {
                return !local.feed.contains{ $0.kind == 1111 && $0.author == item.author && $0.tag("I") == item.tag("I") && $0.tags.contains(where:{$0.count >= 3 && $0[0] == "l" && $0[1] == "review"}) && ($0.at > item.at || ($0.at == item.at && $0.id > item.id)) }
            }
            if item.author == account {
                for publication in config.map(collection:"publications").values {
                    let o = publication.object
                    let ids = (o["publicEventIds"]?.array.compactMap(\.string) ?? []) + (o["rumorIds"]?.array.compactMap(\.string) ?? [])
                    if ids.contains(item.id), o["withdrawn"] == .bool(true) { return false }
                }
            }
            return true
        }.sorted{$0.at > $1.at}
    }
    func publicationLabel(_ key: String) -> String {
        let value = config.map(collection:"publications")[key]?.object ?? [:]
        if let summary = value["summary"]?.string { return "Public passage: " + summary }
        let id = key.split(separator:":",maxSplits:1).last.map(String.init) ?? key
        if key.hasPrefix("shelf:") { return "Shelf: " + (config.map(collection:"shelves")[id]?.object["name"]?.string ?? "Bookshelf") }
        if key.hasPrefix("review:") { return "Review: " + (config.map(collection:"reviews")[id]?.object["bookTitle"]?.string ?? "Book") }
        if key.hasPrefix("activity:") { return "Shared reading activity" }
        if key.hasPrefix("highlight:") { return "Public passage" }
        if key.hasPrefix("group:") { return "Encrypted group list" }
        if key == "reader" { return "Public reader discovery" }
        return key.hasPrefix("file:") || key.hasPrefix("link:") ? "Shared EPUB copy" : "Shared item"
    }
    func deliveryLabel(_ item: SocialFeedItem) -> String? {
        guard item.author == account else { return nil }
        for (key,value) in config.map(collection:"publications") {
            let o = value.object
            let ids = (o["publicEventIds"]?.array.compactMap(\.string) ?? []) + (o["rumorIds"]?.array.compactMap(\.string) ?? [])
            guard ids.contains(item.id) else { continue }
            guard let delivery = outboxItems.last(where:{$0.key == key}) else {
                if let history = local.deliveryHistory[key] { return history.cancelled ? "Cancelled" : "Accepted for \(history.accepted) of \(history.total) deliveries" }
                continue
            }
            if delivery.cancelled { return "Cancelled" }
            if let reason = delivery.holdReason { return "Waiting: " + reason }
            return "Accepted for \(delivery.delivered) of \(delivery.deliveries.count) deliveries"
        }
        return "Found on your relays or your private copy arrived"
    }
    func recipients(_ audience: String) throws -> [String] {
        if audience == "public" || audience == "private" { return [] }
        guard followsLoaded else { throw AlexandriaError.invalid("Refresh first to verify current follows and groups") }
        let result: [String]
        if audience == "follows" { result = follows }
        else { result = local.groups.first(where:{$0.id == audience})?.members ?? [] }
        let unique = Array(Set(result)).sorted()
        guard !unique.isEmpty, unique.count <= 500 else { throw AlexandriaError.invalid("Choose a nonempty audience with at most 500 people") }; return unique
    }
    func enqueue(_ template: NostrEventTemplate, audience: String, key: String, label: String,
                 directRecipients: [String]? = nil) async throws {
        let identity = try signer()
        var template = template
        if template.kind >= 10000 || template.kind == 3 {
            let coordinate = String(template.kind) + ":" + (template.tags.first(where:{$0.first == "d" && $0.count > 1})?[1] ?? "")
            let now = Int(Date().timeIntervalSince1970)
            let prior = local.signedTimes[coordinate] ?? 0
            let synced = Int((config.map(collection:"publications")[key]?.object["at"]?.integer ?? 0)/1000)
            template.createdAt = max(template.createdAt,(prior <= now+300 ? prior : 0)+1,(synced <= now+300 ? synced : 0)+1)
            local.signedTimes[coordinate] = template.createdAt; try save()
        }
        guard audience != "private" else { status = "Only me: nothing was published"; return }
        var deliveries: [SocialDelivery] = []
        var publicIDs: [String] = []; var rumorIDs: [String] = []; var resolved: [String] = []
        local.policies[key] = audience; if let directRecipients { local.directRecipients[key] = directRecipients }; try save()
        let generation = max(Int64(Date().timeIntervalSince1970*1000),(config.map(collection:"publications")[key]?.object["at"]?.integer ?? 0)+1)
        try await queue().cancel(key:key)
        if audience == "public" {
            let event = try await identity.signAsync(kind:template.kind,tags:template.tags,content:template.content,time:template.createdAt)
            deliveries.append(SocialDelivery(event:event,relays:try checkedRelays(),recipient:nil)); publicIDs.append(event.id)
            if event.kind != 3 && event.kind != 10050 && event.kind != 30000 { ingest(event:event,encrypted:false) }
        } else {
            var people = try directRecipients ?? recipients(audience)
            if (try? await inboxRelays(identity.publicKey)) != nil { people.append(identity.publicKey) }
            resolved = Array(Set(people)).sorted()
            for person in resolved {
                let relays = try await inboxRelays(person)
                var privateTemplate = template
                if privateTemplate.kind == 15 { privateTemplate.tags.removeAll{$0.first == "p"}; privateTemplate.tags.append(["p",person]) }
                let wrap = try await SocialGiftWrap.wrapAsync(template:privateTemplate,author:identity,recipient:person)
                rumorIDs.append(SocialRumor(template:privateTemplate,pubkey:identity.publicKey).id)
                deliveries.append(SocialDelivery(event:wrap,relays:relays,recipient:person))
            }
        }
        if audience != "public" { var own = template; if own.kind == 15 { own.tags.removeAll{$0.first == "p"}; own.tags.append(["p",identity.publicKey]) }; let ownID = SocialRumor(template:own,pubkey:identity.publicKey).id; if !rumorIDs.contains(ownID) { rumorIDs.append(ownID) } }
        let old = config.map(collection:"publications")[key]?.object ?? [:]
        let oldRecipients = old["everRecipients"]?.array.compactMap(\.string) ?? []
        var publication: [String:Any] = ["key":key,"audience":audienceJSON(audience),"recipients":resolved,"everRecipients":Array(Set(oldRecipients + resolved)),"publicEventIds":Array(Set(publicIDs + (old["publicEventIds"]?.array.compactMap(\.string) ?? []))).suffix(50).map{$0},"rumorIds":Array(Set(rumorIDs + (old["rumorIds"]?.array.compactMap(\.string) ?? []))).suffix(2000).map{$0},"at":generation,"withdrawn":false]
        if let d = template.tags.first(where:{$0.first == "d" && $0.count > 1})?[1] { publication["address"] = "\(template.kind):\(identity.publicKey):\(d)" }
        try config.set(collection:"publications",key:key,value:publication); try save()
        try await queue().enqueue(label:label,key:key,generation:generation,revision:"pub:"+String(generation),deliveries:deliveries)
        if audience != "public", template.kind != 5 {
            var own = template; if own.kind == 15 { own.tags.removeAll{$0.first == "p"}; own.tags.append(["p",identity.publicKey]) }
            let rumor = SocialRumor(template:own,pubkey:identity.publicKey)
            let stripped = own.tags.filter{ !["p","decryption-key","decryption-nonce"].contains($0.first ?? "") }
            ingest(.init(id:rumor.id,author:identity.publicKey,kind:own.kind,tags:stripped,content:own.content,at:own.createdAt,encrypted:true))
        }
        try save()
        do { try await flush() } catch { status = "Signed events are saved for retry: " + error.localizedDescription; outboxItems = try await queue().items() }
    }
    func flush() async throws {
        let identity = try signer()
        if deferDelivery { outboxItems = try await queue().items(); return }
        // A queue item without a proven current config revision cannot be sent.
        for item in try await queue().items() where !item.cancelled {
            guard let key = item.key, let revision = item.revision, let current = config.map(collection:"publications")[key], revision == "pub:"+String(current.object["at"]?.integer ?? 0) else {
                if let key = item.key { try await queue().cancel(key:key) } else { throw AlexandriaError.invalid("A saved outgoing item has no proven sharing policy and is held") }
                continue
            }
        }
        let permitted = followsLoaded ? Set(follows + local.groups.flatMap(\.members) + local.directRecipients.values.flatMap{$0}) : nil
        var policies: [String:Set<String>] = [:]
        for (key,audience) in local.policies {
            guard let publication = config.map(collection:"publications")[key] else { continue }
            let original = publication.object["audience"]?.object ?? [:]
            let frozen = Set(publication.object["recipients"]?.array.compactMap(\.string) ?? [])
            if audience == "direct" {
                guard original["kind"]?.string == "private", local.directRecipients[key] != nil else { continue }
                policies[key] = Set(local.directRecipients[key] ?? []).intersection(frozen)
            } else if audience == "follows" {
                guard original["kind"]?.string == "follows", followsLoaded else { continue }
                policies[key] = Set(follows).intersection(frozen)
            } else if audience != "public" && audience != "private" {
                guard original["kind"]?.string == "group", original["groupId"]?.string == audience else { continue }
                policies[key] = Set((try? recipients(audience)) ?? []).intersection(frozen)
            }
        }
        let revisions = config.map(collection:"publications").mapValues { "pub:" + String($0.object["at"]?.integer ?? 0) }
        try await queue().flush(identity:identity,allowedRecipients:permitted,revisions:revisions,audiences:policies,publisher:publisherOverride)
        try checkContext(); outboxItems = try await queue().items(); rememberDeliveryResults(); try save()
    }
    func rememberDeliveryResults() {
        for item in outboxItems { if let key = item.key { local.deliveryHistory[key] = .init(generation:item.generation,accepted:item.delivered,total:item.deliveries.count,attempts:item.attempts,cancelled:item.cancelled,error:item.lastError) } }
        let newest = local.deliveryHistory.sorted{$0.value.generation > $1.value.generation}.prefix(300)
        local.deliveryHistory = Dictionary(uniqueKeysWithValues:newest.map{($0.key,$0.value)})
    }
    func pruneOutbox() async throws {
        outboxItems = try await queue().items(); rememberDeliveryResults(); try save()
        let removed = try await queue().removeCompleted(); outboxItems = try await queue().items()
        status = "Removed \(removed) completed or cancelled local queue records. This does not revoke anything; delivery summaries are retained."
    }
    func setInbox() async throws {
        let identity = try signer()
        var tags = local.inbox?.tags.filter{$0.first != "relay"} ?? []
        tags += try checkedRelays().map{["relay",$0]}
        let template = NostrEventTemplate(kind:10050,tags:tags,content:local.inbox?.content ?? "",createdAt:max(Int(Date().timeIntervalSince1970),(local.inbox?.created_at ?? 0)+1))
        try await enqueue(template,audience:"public",key:"inbox",label:"NIP-17 inbox relays")
        local.inbox = try await identity.signAsync(kind:10050,tags:tags,content:template.content,time:template.createdAt); try save()
    }
    func follow(_ text: String, enabled: Bool) async throws {
        let target = try publicKey(text)
        guard followsLoaded else { throw AlexandriaError.invalid("Refresh your latest follow list before editing") }
        // Apply a narrowing locally before signer/relay awaits can flush older content.
        var next = follows
        if enabled { if !next.contains(target) { next.append(target) } } else { next.removeAll{$0 == target} }
        local.pendingFollows = next; try save()
        if !enabled {
            for (key,source) in local.policies where source == "follows" { try await queue().cancel(key:key) }
        }
        let template = try SocialEvents.follows(base:local.follows,target:target,follow:enabled)
        let signed = try await signer().signAsync(kind:template.kind,tags:template.tags,content:template.content,time:template.createdAt)
        try checkContext(); local.follows = signed; try save()
        try await enqueue(template,audience:"public",key:"follows",label:enabled ? "Follow reader" : "Unfollow reader")
    }
    func publicKey(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let key = NostrKeys.publicKeyHex(npub:text) ?? (SocialGiftWrap.validHex(text,bytes:32) ? text.lowercased() : nil) else { throw AlexandriaError.invalid("Enter the reader's npub or public key, never their secret key") }; return key
    }
    func saveGroup(name: String, members: String, existing: SocialGroupRecord? = nil) async throws {
        try checkContext()
        let people = try members.split(whereSeparator:{$0 == "," || $0.isWhitespace}).map{try publicKey(String($0))}
        guard !name.trimmingCharacters(in:.whitespaces).isEmpty, people.count <= 200 else { throw AlexandriaError.invalid("A group needs a name and at most 200 public identities") }
        let groupID: String
        if let existing { groupID = existing.id } else { groupID = try Identity.random(12).hex }
        let group = SocialGroupRecord(id:groupID,name:name,members:Array(Set(people)),updatedAt:max(Int64(Date().timeIntervalSince1970*1000),(existing?.updatedAt ?? 0)+1))
        if let i = local.groups.firstIndex(where:{$0.id == group.id}) { local.groups[i] = group } else { local.groups.append(group) }
        try config.set(collection:"groups",key:group.id,value:["id":group.id,"name":group.name,"members":group.members,"updatedAt":group.updatedAt,"deleted":false]); try save()
        for (key,source) in local.policies where source == group.id { try await queue().cancel(key:key) }
        let template = try await SocialEvents.groupAsync(id:group.id,name:group.name,members:group.members,updatedAt:group.updatedAt,identity:signer())
        try await enqueue(template,audience:"public",key:"group:"+group.id,label:"Encrypted group list"); try await syncConfig()
    }
    func deleteGroup(_ group: SocialGroupRecord) async throws {
        try checkContext()
        let stamp = max(Int64(Date().timeIntervalSince1970*1000),group.updatedAt+1)
        local.groups.removeAll{$0.id == group.id}
        try config.set(collection:"groups",key:group.id,value:["id":group.id,"name":group.name,"members":[String](),"updatedAt":stamp,"deleted":true]); try save()
        let identity = try signer()
        let encrypted = try await identity.encryptAsync(Data("[]".utf8),peer:nil)
        try await enqueue(.init(kind:30000,tags:[["d","alexandria-"+group.id]],content:encrypted),audience:"public",key:"group:"+group.id,label:"Delete group")
        try await enqueue(SocialEvents.deletion(ids:[],addresses:["30000:"+identity.publicKey+":alexandria-"+group.id],kinds:[30000]),audience:"public",key:"delete-group:"+group.id,label:"Remove group list")
        try await syncConfig()
    }
    func cleanCover(_ book: Book) throws -> Data {
        try checkContext()
        guard let name = book.coverFilename, name == URL(fileURLWithPath:name).lastPathComponent else { throw AlexandriaError.invalid("This book has no cached cover") }
        let bytes = try Data(contentsOf:library.directory.appendingPathComponent(name))
        guard bytes.count <= 10*1024*1024,
              bytes.starts(with:[0xff,0xd8,0xff]) || bytes.starts(with:[0x89,0x50,0x4e,0x47]) || bytes.starts(with:Data("GIF8".utf8)) || (bytes.starts(with:Data("RIFF".utf8)) && bytes.count > 12 && bytes[8..<12] == Data("WEBP".utf8)),
              let source = CGImageSourceCreateWithData(bytes as CFData,nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Int64(width)*Int64(height) <= 40_000_000,
              let cg = CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:1200,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary)
        else { throw AlexandriaError.invalid("Cover is not a supported bounded raster image. Turn off Include cover if you want to publish without it.") }
        let size = CGSize(width:cg.width,height:cg.height)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size:size,format:format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(origin:.zero,size:size)); UIImage(cgImage:cg).draw(in:CGRect(origin:.zero,size:size))
        }
        guard let jpg = image.jpegData(compressionQuality:0.85) else { throw AlexandriaError.invalid("Cover could not be re-encoded") }; return jpg
    }
    func publishPassage(book: Book, text: String, comment: String, includeCover: Bool) async throws {
        let id = UUID().uuidString.lowercased(), key = "highlight:"+UUID().uuidString.lowercased()
        var copy: ShareCopy?
        var coverURL: String?
        if includeCover {
            guard let workspace = library.disk.workspace else { throw AlexandriaError.invalid("Connect share storage before including a cover") }
            let bytes = try cleanCover(book)
            var attempt = ShareCopy(id:id,mode:"cover",bookHash:book.id,title:"Cover for passage from "+book.title,status:"Preparing cover",publicationKey:key)
            local.copies.append(attempt)
            try config.set(collection:"publications",key:key,value:["key":key,"audience":["kind":"public"],"at":attempt.createdAt,"pending":true,"bookSha256":book.id,"summary":String(text.prefix(120))]); try save()
            do {
                let published = try await library.tower().publishCopy(bytes,contentType:"image/jpeg",fileName:"alexandria-cover.jpg",copy:attempt,workspace:workspace) { object in
                    try self.checkContext(); attempt.objectID = object; attempt.status = "Uploading cover"; self.replace(attempt); if let old = self.config.map(collection:"publications")[key] { var v = try JSONSerialization.jsonObject(with:JSONEncoder().encode(old)) as! [String:Any]; v["objectId"] = object; try self.config.set(collection:"publications",key:key,value:v) }; try self.save()
                }
                try checkContext(); attempt.objectID = published.0; attempt.url = published.1; attempt.status = "Cover uploaded · signing passage"; replace(attempt); try save()
                coverURL = published.1; copy = attempt
            } catch {
                copy = local.copies.first{$0.id == id}
                if let object = copy?.objectID { try? await revokeStorage(object,workspace:workspace) }
                if var failed = copy { failed.status = "Cover attempt failed · cleanup may need retry"; replace(failed); try? save() }
                throw error
            }
        }
        do {
            let template = try SocialEvents.highlight(ref:reference(book),book:metadata(book),text:text,comment:comment,coverURL:coverURL)
            try await enqueue(template,audience:"public",key:key,label:"Public passage from "+book.title)
            if var attempt = copy {
                attempt.status = "Public cover · acceptance tracked in outbox"; replace(attempt)
                if let value = config.map(collection:"publications")[key] {
                    var object = try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as! [String:Any]
                    object["objectId"] = attempt.objectID; object["coverUrl"] = coverURL; object["bookSha256"] = book.id; object["summary"] = String(text.prefix(120)); object["pending"] = false
                    try config.set(collection:"publications",key:key,value:object)
                }
            }
            try save(); try? await syncConfig()
        } catch {
            if let copy, let object = copy.objectID, let workspace = library.disk.workspace { try? await revokeStorage(object,workspace:workspace) }
            throw error
        }
    }
    func audienceJSON(_ audience: String) -> [String:Any] {
        if ["private","public","follows"].contains(audience) { return ["kind":audience] }
        if audience == "direct" { return ["kind":"private"] } // Direct replies have no reusable audience default.
        return ["kind":"group","groupId":audience]
    }
    func syncConfig() async throws {
        _ = try queue()
        if let configSyncOverride { try await configSyncOverride(); return }
        guard let workspace = library.disk.workspace else { return }
        let api = try library.tower(), identity = try signer()
        var merged = config
        let replicas = try await api.rows(workspace,"alexandria.social")
        guard replicas.count <= 128 else { throw AlexandriaError.invalid("Too many private social replicas for a bounded refresh; local changes remain saved") }
        var envelopeBytes = 0
        for row in replicas {
            guard let data = row["data"] as? [String:Any], let envelope = data["envelope"] as? String,
                  let event = try? JSONDecoder().decode(NostrEvent.self,from:Data(envelope.utf8)),
                  let other = try? await SocialEnvelope.openAsync(event,identity:identity) else { continue }
            envelopeBytes += envelope.utf8.count
            guard envelopeBytes <= 8*1024*1024 else { throw AlexandriaError.invalid("Social replicas exceed this refresh budget; local changes remain saved") }
            merged = merged.merged(with:other)
        }
        for row in try await api.rows(workspace,"alexandria.shares") {
            guard let d = row["data"] as? [String:Any], d["mode"] as? String != "cover", let object = d["storage_object_id"] as? String,
                  UUID(uuidString:object) != nil, let rowID = row["row_id"] as? String else { continue }
            let id = String(rowID.dropFirst(identity.publicKey.count+1))
            if !local.copies.contains(where:{$0.objectID == object || $0.id == id}) {
                let key = id.hasPrefix("link-") ? "link:"+String(id.dropFirst(5)) : "file:"+id
                let pub = merged.map(collection:"publications")[key]?.object ?? [:]
                var copy = ShareCopy(id:id,mode:d["mode"] as? String ?? "encrypted",bookHash:pub["bookSha256"]?.string ?? "",title:"Recovered share",objectID:object,url:pub["linkUrl"]?.string,status:"Recovered · inspect or revoke",revoked:pub["withdrawn"] == .bool(true))
                if let book = library.disk.books.first(where:{$0.id == copy.bookHash}) { copy.title = book.title }
                local.copies.append(copy)
            }
        }
        try checkContext(); config = merged
        if let relays = config.fields["settings"]?.object["value"]?.object["relays"]?.array.compactMap(\.string), !relays.isEmpty { local.relays = relays }
        let deletedGroupIDs = Set(config.map(collection:"groups").values.filter{$0.object["deleted"] == .bool(true)}.compactMap{$0.object["id"]?.string})
        local.groups.removeAll{deletedGroupIDs.contains($0.id)}
        for value in config.map(collection:"groups").values {
            let o = value.object
            guard o["deleted"] != .bool(true), let id = o["id"]?.string, let name = o["name"]?.string else { continue }
            let record = SocialGroupRecord(id:id,name:name,members:o["members"]?.array.compactMap(\.string) ?? [],updatedAt:o["updatedAt"]?.integer ?? 0)
            if let i = local.groups.firstIndex(where:{$0.id == id}) { local.groups[i] = record } else { local.groups.append(record) }
        }
        for (key,value) in config.map(collection:"publications") where value.object["withdrawn"] == .bool(true) {
            try await queue().cancel(key:key)
        }
        try save()
        let event = try await SocialEnvelope.sealAsync(config,identity:identity)
        try await api.put(workspace,"alexandria.social",suffix:library.disk.device,data:["v":1,"device":library.disk.device,"envelope":canonical(event)])
        try checkContext()
    }
    func withdraw(key: String) async throws {
        try await queue().cancel(key:key)
        guard let existing = config.map(collection:"publications")[key] else { return }
        let o = existing.object
        var object = try JSONSerialization.jsonObject(with:JSONEncoder().encode(existing)) as! [String:Any]
        object["withdrawn"] = true; object["retractPending"] = true
        object["at"] = max(Int64(Date().timeIntervalSince1970*1000),(o["at"]?.integer ?? 0)+1)
        try config.set(collection:"publications",key:key,value:object); try save()
        if let objectID = o["objectId"]?.string, let workspace = library.disk.workspace, key.hasPrefix("highlight:") || key.hasPrefix("file:") || key.hasPrefix("link:") { try await revokeStorage(objectID,workspace:workspace); try checkContext() }
        let publicIDs = o["publicEventIds"]?.array.compactMap(\.string) ?? []
        let rumorIDs = o["rumorIds"]?.array.compactMap(\.string) ?? []
        let recipients = o["everRecipients"]?.array.compactMap(\.string) ?? []
        if !publicIDs.isEmpty {
            let deletion = SocialEvents.deletion(ids:publicIDs,addresses:o["address"]?.string.map{[$0]} ?? [],kinds:[])
            try await enqueue(deletion,audience:"public",key:"retract:"+key+":"+UUID().uuidString,label:"Remove public post")
        }
        if !rumorIDs.isEmpty && !recipients.isEmpty {
            let deletion = SocialEvents.deletion(ids:rumorIDs,addresses:[],kinds:[])
            try await enqueue(deletion,audience:"direct",key:"retract:"+key+":"+UUID().uuidString,label:"Private sharing tombstone",directRecipients:recipients)
        }
        object["retractPending"] = false
        try config.set(collection:"publications",key:key,value:object); try save()
    }
    func saveShelf(name: String, audience: String, id existingID: String? = nil, bookIDs: Set<String>? = nil) async throws {
        try checkContext()
        guard !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw AlexandriaError.invalid("Name your shelf") }
        let id = existingID ?? UUID().uuidString.lowercased()
        let books = library.disk.books.filter{bookIDs == nil || bookIDs!.contains($0.id)}
        let stamp = Int64(Date().timeIntervalSince1970*1000)
        try config.set(collection:"shelves",key:id,value:["id":id,"name":name,"books":books.map(\.id),"audience":audienceJSON(audience),"updatedAt":stamp,"deleted":false]); try save()
        let template = SocialEvents.shelf(id:id,name:name,books:books.map(metadata))
        if audience == "private" { try await withdraw(key:"shelf:"+id) }
        else { if config.map(collection:"publications")["shelf:"+id] != nil { try await withdraw(key:"shelf:"+id) }; try await enqueue(template,audience:audience,key:"shelf:"+id,label:"Shelf “"+name+"”") }
        try await syncConfig()
    }
    func saveReview(book: Book, text: String, rating: Int?, spoiler: Bool, audience: String) async throws {
        try checkContext()
        let ref = try reference(book), id = ref.externalId
        let now = Int64(Date().timeIntervalSince1970*1000)
        let created = config.map(collection:"reviews")[id]?.object["createdAt"]?.integer ?? now
        var referenceJSON: [String:Any] = ["sha256":book.id]; if let isbn = book.isbn { referenceJSON["isbn"] = isbn }
        var value: [String:Any] = ["id":id,"book":referenceJSON,"bookTitle":book.title,"bookAuthors":book.authors,"text":text,"spoiler":spoiler,"audience":audienceJSON(audience),"createdAt":created,"updatedAt":now,"deleted":false]
        if let rating { value["rating"] = rating }
        let template = try SocialEvents.review(ref:ref,book:metadata(book),text:text,rating:rating,spoiler:spoiler)
        try config.set(collection:"reviews",key:id,value:value); try save()
        // Review edits publish a new review and retract previous versions.
        if config.map(collection:"publications")["review:"+id] != nil { try await withdraw(key:"review:"+id) }
        if audience != "private" { try await enqueue(template,audience:audience,key:"review:"+id,label:"Review of "+book.title) }
        try await syncConfig()
    }
    func shareActivity(book: Book, progress: Int, audience: String) async throws {
        try checkContext()
        let ref = try reference(book), stamp = Int64(Date().timeIntervalSince1970*1000)
        try config.set(collection:"activity",key:book.id,value:["audience":audienceJSON(audience),"updatedAt":stamp]); try save()
        if audience == "private" { try await withdraw(key:"activity:"+ref.externalId) }
        else {
            if config.map(collection:"publications")["activity:"+ref.externalId] != nil { try await withdraw(key:"activity:"+ref.externalId) }
            let template = try SocialEvents.activity(ref:ref,book:metadata(book),status:progress == 100 ? "finished" : "reading",progress:progress)
            try await enqueue(template,audience:audience,key:"activity:"+ref.externalId,label:"Reading "+book.title)
        }
        try await syncConfig()
    }
    func defaultAudience(_ kind: String) -> String {
        let o = config.fields["settings"]?.object["value"]?.object[kind+"Default"]?.object ?? [:]
        return o["kind"]?.string == "group" ? (o["groupId"]?.string ?? "private") : (o["kind"]?.string ?? "private")
    }
    func setDefaults(_ defaults: [String:String]) async throws {
        try checkContext()
        var settings = config.fields["settings"]?.object["value"]?.object ?? [:]
        for (kind,audience) in defaults {
            let encoded = try JSONSerialization.data(withJSONObject:audienceJSON(audience)); settings[kind+"Default"] = try JSONDecoder().decode(SocialJSON.self,from:encoded)
        }
        let value = try JSONSerialization.jsonObject(with:JSONEncoder().encode(SocialJSON.object(settings))) as! [String:Any]
        try config.setSettings(value:value,updatedAt:Int64(Date().timeIntervalSince1970*1000)); try save(); try await syncConfig()
    }
    func saveRelays(_ values: [String]) throws {
        try checkContext()
        let previous = local.relays; local.relays = values
        do { _ = try checkedRelays() } catch { local.relays = previous; throw error }
        var settings = config.fields["settings"]?.object["value"]?.object ?? [:]
        settings["relays"] = .array(values.map(SocialJSON.string))
        let encoded = try JSONEncoder().encode(SocialJSON.object(settings))
        let dictionary = try JSONSerialization.jsonObject(with:encoded) as! [String:Any]
        try config.setSettings(value:dictionary,updatedAt:Int64(Date().timeIntervalSince1970*1000)); try save()
    }
    func discover(enabled: Bool, name: String) async throws {
        try checkContext()
        var settings = config.fields["settings"]?.object["value"]?.object ?? [:]
        settings["discoverable"] = .bool(enabled); settings["discoveryName"] = name.isEmpty ? .null : .string(name)
        let value = try JSONSerialization.jsonObject(with:JSONEncoder().encode(SocialJSON.object(settings))) as! [String:Any]
        try config.setSettings(value:value,updatedAt:Int64(Date().timeIntervalSince1970*1000)); try save()
        let d = "org.wingman.alexandria.reader.v1"
        let content = enabled ? canonical(["v":SocialJSON.number(1),"name":.string(String(name.prefix(80)))]) : "{\"v\":1,\"withdrawn\":true}"
        let tags = enabled ? [["d",d],["t","alexandria-reader"],["alt","Alexandria reader (opt-in discovery)"],["L","org.wingman.alexandria"],["l","reader","org.wingman.alexandria"]] : [["d",d],["status","withdrawn"]]
        if !enabled { try await withdraw(key:"reader") }
        try await enqueue(.init(kind:30078,tags:tags,content:content),audience:"public",key:"reader",label:enabled ? "Reader discovery" : "Withdraw reader discovery"); try await syncConfig()
    }
    func metadata(_ book: Book) -> SocialBook { SocialBook(title:book.title,authors:book.authors,isbn:book.isbn) }
    func reference(_ book: Book) throws -> SocialBookReference { try SocialBookReference(isbn:book.isbn,sha256:book.id) }
    func payloadURL(_ id: String) -> URL { path.deletingLastPathComponent().appendingPathComponent("upload-"+id+".bin") }
    func shareBook(_ book: Book, mode: String, audience: String, confirmed: Bool, batch: EPUBBatch? = nil, selected: Set<String>? = nil) async throws {
        try checkContext()
        guard confirmed else { throw AlexandriaError.invalid("Confirm your right to redistribute this EPUB") }
        guard library.disk.workspace != nil else { throw AlexandriaError.invalid("Connect an NStack workspace with app-bound sharing storage") }
        if local.copies.contains(where:{$0.bookHash == book.id && $0.mode == mode && !($0.revoked) && local.uploads[$0.id]?.completed == false}) {
            throw AlexandriaError.invalid("This book already has an unfinished share. Retry or cancel that saved attempt first.")
        }
        let privateShare = mode == "encrypted"
        if let batch { try EPUBBatch.validate(count:batch.count,names:batch.shelves) }
        var people = privateShare && selected == nil ? try recipients(audience) : []
        if let selected {
            guard privateShare, audience == "follows", batch != nil, followsLoaded, !selected.isEmpty, selected.count <= 500, selected.isSubset(of:follows) else { throw AlexandriaError.invalid("Review selected follows") }
            people = selected.sorted()
        }
        let bytes = try Data(contentsOf:library.file(book),options:.mappedIfSafe)
        guard SHA256Hex.of(bytes) == book.id else { throw AlexandriaError.invalid("EPUB checksum changed") }
        var payload = bytes; var key: Data?; var nonce: Data?
        if privateShare { let encrypted = try await Task.detached(priority:.userInitiated) { try SharedEPUB.encrypt(bytes) }.value; try checkContext(); payload = encrypted.bytes; key = encrypted.key; nonce = encrypted.nonce }
        var copy = ShareCopy(mode:mode,bookHash:book.id,title:book.title)
        if mode == "link" { copy.id = "link-" + copy.id }
        let attempt = SocialUploadAttempt(id:copy.id,mode:mode,audience:audience,recipients:people,keyHex:key?.hex,nonceHex:nonce?.hex,payloadHash:SHA256Hex.of(payload),plainSize:bytes.count,batch:batch)
        local.copies.append(copy); local.uploads[copy.id] = attempt
        // Intent/key/recipient snapshot is durable before any publication or byte upload.
        try save(); try payload.write(to:payloadURL(copy.id),options:[.atomic,.completeFileProtection])
        try await continueShare(copy.id)
    }
    func continueShare(_ id: String) async throws {
        try checkContext()
        guard UUID(uuidString:id.hasPrefix("link-") ? String(id.dropFirst(5)) : id) != nil else { throw AlexandriaError.invalid("Saved upload identifier is invalid; use sharing recovery") }
        guard var attempt = local.uploads[id], !attempt.completed,
              var copy = local.copies.first(where:{$0.id == id}), !copy.revoked else { throw AlexandriaError.invalid("This attempt is already complete or revoked") }
        guard ["encrypted","public","link"].contains(attempt.mode), (1...SharedEPUB.maximumSize).contains(attempt.plainSize), SocialGiftWrap.validHex(attempt.payloadHash,bytes:32) else { throw AlexandriaError.invalid("Saved upload metadata is invalid; use sharing recovery") }
        if attempt.mode == "encrypted" { guard let key = attempt.keyHex, let nonce = attempt.nonceHex, SocialGiftWrap.validHex(key,bytes:32), SocialGiftWrap.validHex(nonce,bytes:12), !attempt.recipients.isEmpty, attempt.recipients.count <= 500, attempt.recipients.allSatisfy({SocialGiftWrap.validHex($0,bytes:32)}) else { throw AlexandriaError.invalid("Saved encrypted upload metadata is invalid; use sharing recovery") } }
        guard let workspace = library.disk.workspace, let book = library.disk.books.first(where:{$0.id == copy.bookHash}) else { throw AlexandriaError.invalid("The original book or workspace is unavailable") }
        if attempt.mode == "encrypted" {
            let current = try attempt.batch != nil && attempt.audience == "follows" && followsLoaded ? Set(follows) : Set(recipients(attempt.audience))
            guard Set(attempt.recipients).isSubset(of:current) else {
                try await queue().cancel(key:"file:"+id)
                throw AlexandriaError.invalid("The audience was narrowed. Revoke this attempt, then explicitly create a fresh share with a new encryption key.")
            }
        }
        let payloadFile = payloadURL(id)
        let expectedSize = attempt.plainSize + (attempt.mode == "encrypted" ? 16 : 0)
        guard try payloadFile.resourceValues(forKeys:[.fileSizeKey]).fileSize == expectedSize else { throw AlexandriaError.invalid("Saved upload payload size changed; revoke this attempt") }
        let payload = try Data(contentsOf:payloadFile,options:.mappedIfSafe)
        guard payload.count == expectedSize, SHA256Hex.of(payload) == attempt.payloadHash else { throw AlexandriaError.invalid("Saved upload payload failed verification; revoke this attempt") }
        attempt.cancelled = false; attempt.error = nil; attempt.phase = "Uploading"; local.uploads[id] = attempt
        activeUpload = id; uploadProgress = 0; try save()
        do {
            let published: (String,String)
            if let publishCopyOverride { published = try await publishCopyOverride(payload,copy,workspace) }
            else { published = try await library.tower().publishCopy(payload,contentType:attempt.mode == "encrypted" ? "application/octet-stream" : "application/epub+zip",fileName:attempt.mode == "encrypted" ? "alexandria-share.bin" : "book.epub",copy:copy,workspace:workspace,preparedUpload:copy.uploadURL,onPrepared:{ object,upload in
                try self.checkContext(); copy.objectID = object; copy.uploadURL = upload; copy.status = "Uploading"; self.replace(copy); try self.save()
            },progress:{ value in Task { @MainActor in if self.activeUpload == id { self.uploadProgress = value } } }) { _ in } }
            try checkContext(); try Task.checkCancellation()
            copy.objectID = published.0; copy.url = published.1; copy.status = attempt.mode == "link" ? "Link ready · anyone with the URL" : "Uploaded · waiting for announcement"
            replace(copy); try recordCopy(copy); try save()
            if attempt.mode != "link" {
                let identity = try signer()
                if attempt.mode == "encrypted" {
                    var people = attempt.recipients
                    if (try? await inboxRelays(identity.publicKey)) != nil { people.append(identity.publicKey) }
                    var template = try SocialEvents.privateFile(recipient:attempt.recipients[0],url:published.1,keyHex:attempt.keyHex!,nonceHex:attempt.nonceHex!,cipherSHA:attempt.payloadHash,plainSHA:book.id,size:Int64(attempt.plainSize),book:metadata(book))
                    template.tags += attempt.batch?.tags ?? []
                    // Keep the original group/follow policy for revalidation; never broaden a retry's snapshot.
                    try await enqueue(template,audience:attempt.audience,key:"file:"+id,label:book.title,directRecipients:people)
                } else {
                    let template = try SocialEvents.publicFile(url:published.1,sha:book.id,size:Int64(attempt.plainSize),book:metadata(book))
                    try await enqueue(template,audience:"public",key:"file:"+id,label:book.title)
                }
                copy.status = "Announced · check Outbox for acceptance"
            }
            attempt.phase = "Queued or complete"; attempt.completed = true; local.uploads[id] = attempt
            replace(copy); try recordCopy(copy); try save(); try? await syncConfig()
            try? FileManager.default.removeItem(at:payloadURL(id))
        } catch {
            attempt.phase = error is CancellationError ? "Cancelled" : "Retry available"
            attempt.cancelled = error is CancellationError; attempt.error = error.localizedDescription; local.uploads[id] = attempt
            if let current = local.copies.first(where:{$0.id == id}) { copy.objectID = current.objectID; copy.uploadURL = current.uploadURL }
            copy.status = attempt.phase + ": " + error.localizedDescription; replace(copy); try? save(); throw error
        }
    }
    func cancelUpload(_ id: String) {
        guard var attempt = local.uploads[id] else { return }; attempt.cancelled = true; attempt.phase = "Cancelled"; local.uploads[id] = attempt
        if activeUpload == id { operationTask?.cancel() }
        if let outbox { Task { try? await outbox.cancel(key:"file:"+id) } }
        try? save()
    }
    func resumeUploads() async throws {
        var failure: Error?
        for attempt in local.uploads.values.sorted(by:{$0.id < $1.id}) where !attempt.cancelled && !attempt.completed {
            try checkContext()
            try Task.checkCancellation()
            do { try await continueShare(attempt.id) }
            catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
    func publicationKey(for copy: ShareCopy) -> String {
        if let key = copy.publicationKey { return key }
        return copy.mode == "link" ? "link:" + (copy.id.hasPrefix("link-") ? String(copy.id.dropFirst(5)) : copy.id) : "file:" + copy.id
    }
    func revokeStorage(_ object: String, workspace: Workspace) async throws {
        try checkContext()
        if let revokeCopyOverride { try await revokeCopyOverride(object,workspace) }
        else { try await library.tower().revokeCopy(object,workspace:workspace) }
        try checkContext()
    }
    func recordCopy(_ copy: ShareCopy) throws {
        let key = publicationKey(for:copy)
        let old = config.map(collection:"publications")[key]
        var value = old.flatMap{try? JSONSerialization.jsonObject(with:JSONEncoder().encode($0)) as? [String:Any]} ?? [:]
        value["key"] = key; value["audience"] = value["audience"] ?? ["kind":"private"]
        value["at"] = value["at"] ?? copy.createdAt
        value["objectId"] = copy.objectID; value["bookSha256"] = copy.bookHash
        value["pending"] = copy.url == nil; value["withdrawn"] = copy.revoked
        if copy.mode == "link" { value["linkUrl"] = copy.url }
        try config.set(collection:"publications",key:key,value:value)
    }
    func replace(_ copy: ShareCopy) { if let index = local.copies.firstIndex(where:{$0.id == copy.id}) { local.copies[index] = copy } }
    func revoke(_ copy: ShareCopy) async throws {
        guard let workspace = library.disk.workspace, let object = copy.objectID else { throw AlexandriaError.invalid("Share has no uploaded object") }
        cancelUpload(copy.id)
        let key = publicationKey(for:copy)
        try await queue().cancel(key:key)
        try await revokeStorage(object,workspace:workspace)
        try checkContext()
        do { try await withdraw(key:key) } catch { var pending = copy; pending.status = "URL revoked · relay tombstone pending: " + error.localizedDescription; replace(pending); try save(); throw error }
        var changed = copy; changed.revoked = true; changed.status = "Publication revoked; downloaded copies remain"; replace(changed); try save(); try await syncConfig()
    }
    func receive(_ item: SocialFeedItem) async throws {
        let identity = try signer()
        guard let hash = item.tag("ox"), let size = item.tag("size").flatMap(Int.init) else { throw AlexandriaError.invalid("Incomplete EPUB metadata") }
        let encrypted = item.kind == 15
        if encrypted {
            guard item.encrypted, item.tags.filter({$0.first == "p"}).map({Array($0.dropFirst()).first ?? ""}) == [identity.publicKey], item.tag("file-type") == "application/epub+zip", item.tag("encryption-algorithm") == "aes-gcm" else { throw AlexandriaError.invalid("Invalid private file message") }
        } else { guard item.kind == 1063, item.tag("m") == "application/epub+zip", item.tag("x") == hash else { throw AlexandriaError.invalid("Invalid public EPUB metadata") } }
        guard let url = URL(string:encrypted ? item.content : (item.tag("url") ?? "")) else { throw AlexandriaError.invalid("Invalid file URL") }
        let shared = SharedEPUB(url:url,plaintextHash:hash,size:size,ciphertextHash:encrypted ? item.tag("x") : nil,key:encrypted ? item.tag("decryption-key").flatMap(Data.init(hex:)) : nil,nonce:encrypted ? item.tag("decryption-nonce").flatMap(Data.init(hex:)) : nil)
        if encrypted {
            guard shared.key?.count == 32, shared.nonce?.count == 12, shared.ciphertextHash != nil else { throw AlexandriaError.invalid("Incomplete private file key") }
        }
        let bytes = try await shared.download(session:library.transferSession); try checkContext()
        let temporary = library.directory.appendingPathComponent(UUID().uuidString+".epub")
        defer { try? FileManager.default.removeItem(at:temporary) }
        try bytes.write(to:temporary,options:.completeFileProtection); _ = try await library.importBook(temporary)
        status = "Verified EPUB added to your private offline library"
    }
}

struct CollectionPlan: Codable {
    let id: String
    let scope: String
    let recipients: Set<String>
    let files: [String:[String]]

    func validateFiles() throws {
        try EPUBBatch.validateCount(files.count)
        for names in files.values {
            try EPUBBatch.validateNames(names)
        }
    }
}

struct EPUBBatch: Codable, Equatable {
    let id: String
    let scope: String
    let count: Int
    let shelves: [String]

    static func validate(count: Int, names: [String]) throws {
        try validateCount(count)
        try validateNames(names)
    }

    static func validateCount(_ count: Int) throws {
        guard (1...500).contains(count) else { throw AlexandriaError.invalid("Send 1–500 EPUBs at a time. Split larger libraries into shelves.") }
    }

    static func validateNames(_ names: [String]) throws {
        guard names.count <= 100, names.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.utf16.count <= 80 }) else {
            throw AlexandriaError.invalid("Choose at most 100 shelves per EPUB with nonempty names up to 80 UTF-16 units each.")
        }
    }

    var tags: [[String]] {
        [["alexandria-batch",id,scope,String(count)]] + shelves.map { ["alexandria-shelf",$0] }
    }

    static func parse(_ tags: [[String]]) -> Self? {
        let headers = tags.filter { $0.first == "alexandria-batch" }
        guard headers.count == 1, let h = headers.first, h.count == 4,
              UUID(uuidString:h[1]) != nil, ["book","shelf","library"].contains(h[2]),
              let count = Int(h[3]), count > 0 else { return nil }
        let names = tags.compactMap { tag -> String? in
            guard tag.count == 2, tag[0] == "alexandria-shelf", tag[1].utf16.count <= 80,
                  !tag[1].trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
            return tag[1]
        }
        guard names.count == tags.filter({$0.first == "alexandria-shelf"}).count, names.count <= 100 else { return nil }
        return Self(id:h[1].lowercased(),scope:h[2],count:count,shelves:Array(Set(names)).sorted())
    }
}

extension SocialFeedItem {
    var batch: EPUBBatch? { EPUBBatch.parse(tags) }
    var collectionID: String { author + "/" + (batch?.id ?? id) }
}

extension SocialModel {
    func sendCollection(_ plan: CollectionPlan) async throws {
        try checkContext()
        guard local.unfinishedCollection == nil || local.unfinishedCollection?.id == plan.id,
              library.disk.workspace != nil, followsLoaded, !plan.recipients.isEmpty,
              plan.recipients.isSubset(of:follows), plan.recipients.count <= 500 else {
            throw AlexandriaError.invalid("Connect NStack, refresh follows and check the selected recipients or unfinished collection.")
        }
        try plan.validateFiles()
        local.unfinishedCollection = plan
        try save()
        var failures = [String]()
        for hash in plan.files.keys.sorted() {
            try checkContext()
            try Task.checkCancellation()
            // A prepared attempt owns its key, ciphertext and retry or cancellation state.
            if local.copies.contains(where: { $0.bookHash == hash && local.uploads[$0.id]?.batch?.id == plan.id }) { continue }
            guard let book = library.disk.books.first(where:{$0.id == hash}) else {
                failures.append("Original EPUB missing from device")
                continue
            }
            let batch = EPUBBatch(id:plan.id,scope:plan.scope,count:plan.files.count,shelves:plan.files[hash] ?? [])
            do {
                try await shareBook(book,mode:"encrypted",audience:"follows",confirmed:true,batch:batch,selected:plan.recipients)
            } catch { failures.append(book.title + " · " + error.localizedDescription) }
        }
        try checkContext()
        let prepared = local.uploads.values.filter { $0.batch?.id == plan.id }
        if prepared.count == plan.files.count { local.unfinishedCollection = nil }
        try save()
        status = "\(prepared.filter(\.completed).count) of \(plan.files.count) EPUBs queued. Check My shares for delivery and retries."
        if let first = failures.first { throw AlexandriaError.invalid(status + " " + first) }
    }

    var receivedCollections: [[SocialFeedItem]] {
        var seen = Set<String>()
        let items = visibleFeed().filter {
            guard $0.kind == 15, $0.encrypted, $0.author != account, $0.tag("p") == account,
                  let hash = $0.tag("ox"), SocialGiftWrap.validHex(hash,bytes:32) else { return false }
            return seen.insert($0.collectionID + "/" + hash).inserted
        }
        return Dictionary(grouping:items,by: \.collectionID).values.sorted { $0[0].at > $1[0].at }
    }

    func acceptFiles(_ items: [SocialFeedItem], cloud: Bool) async throws {
        try checkContext()
        if cloud && library.disk.workspace == nil { throw AlexandriaError.invalid("Connect your NStack first") }
        var failures = 0
        var pending = [(Book,SocialFeedItem)]()
        var memberships = [String:Set<String>]()
        for item in items {
            try checkContext()
            try Task.checkCancellation()
            do {
                guard let hash = item.tag("ox"), item.collectionID == items.first?.collectionID,
                      item.tag("p") == account, item.encrypted, item.kind == 15 else { throw AlexandriaError.invalid("Wrong recipient") }
                if let existing = library.disk.books.first(where:{$0.id == hash}) {
                    let url = library.file(existing)
                    let digest = try await Task.detached(priority:.utility) { try SHA256Hex.ofFile(url) }.value
                    guard digest == hash else { throw AlexandriaError.invalid("Existing EPUB checksum mismatch") }
                } else { try await receive(item) }
                try checkContext()
                guard let book = library.disk.books.first(where:{$0.id == hash}) else { throw AlexandriaError.invalid("Import failed") }
                if cloud { pending.append((book,item)) }
            } catch { failures += 1 }
        }
        try checkContext()
        if cloud, !pending.isEmpty {
            try library.enqueueUploads(pending.map { $0.0 },updateMetadata:false)
            for (book,item) in pending {
                func job() -> LibraryTransfer? {
                    library.transfers.last { $0.bookID == book.id && $0.direction == "Upload" && $0.workspace == library.disk.workspace && $0.origin == library.disk.origin && $0.state != "Cancelled" }
                }
                while let state = job()?.state, ["Queued","Transferring"].contains(state), let task = library.transferTask {
                    await task.value
                    try checkContext()
                    try Task.checkCancellation()
                }
                guard job()?.state == "Complete" else { failures += 1; continue }
                for name in item.batch?.shelves ?? [] { memberships[name,default:[]].insert(book.id) }
            }
        }
        if let first = items.first {
            for (name,hashes) in memberships {
                try await restoreShelf(first.collectionID,name:name,hashes:hashes)
            }
        }
        status = "\(items.count - failures) of \(items.count) EPUBs " + (cloud ? "copied to your NStack" : "saved on device")
        if failures > 0 { throw AlexandriaError.invalid(status + ". Retry after reconnecting.") }
    }

    func restoreShelf(_ collection: String, name: String, hashes: Set<String>) async throws {
        try checkContext()
        let key = collection + "/" + name
        var id = local.importedShelves[key] ?? UUID().uuidString.lowercased()
        var books = hashes
        if let existing = config.map(collection:"shelves")[id]?.object {
            if existing["audience"]?.object["kind"]?.string == "private", existing["deleted"] != .bool(true),
               existing["name"]?.string == name, config.map(collection:"publications")["shelf:"+id] == nil {
                books.formUnion(existing["books"]?.array.compactMap(\.string) ?? [])
            } else { id = UUID().uuidString.lowercased() }
        }
        local.importedShelves[key] = id
        try await saveShelf(name:name,audience:"private",id:id,bookIDs:books)
    }
}

struct FollowProfile: Codable {
    let name: String?
    let timestamp: Int
    let eventID: String

    static func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in:.whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= 160,
              !text.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
              }) else { return nil }
        return text
    }
}

extension SocialModel {
    func readerName(_ key: String) -> String {
        local.profiles[key]?.name ?? FollowProfile.clean(discoveredReaders.first { $0.id == key }?.name) ?? "Unnamed reader"
    }

    func matchingFollows(_ text: String) -> [String] {
        let term = text.trimmingCharacters(in:.whitespacesAndNewlines)
        return Set(follows).filter { key in
            key != account && SocialGiftWrap.validHex(key,bytes:32) &&
            (term.isEmpty || readerName(key).localizedStandardContains(term) ||
             key.localizedCaseInsensitiveContains(term) ||
             NostrKeys.npub(publicKeyHex:key)?.localizedCaseInsensitiveContains(term) == true)
        }.sorted {
            let order = readerName($0).localizedStandardCompare(readerName($1))
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
    }

    // Read only. Opening People must never run the delivery or config sync queue.
    func loadPeople() async {
        guard let account, (try? checkContext()) != nil else { return }
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["ALEXANDRIA_SIMULATOR_EPUB"] != nil {
            let keys = ["a","b","c"].map { String(repeating:$0,count:64) }
            local.pendingFollows = keys
            for key in keys.prefix(2) {
                local.profiles[key] = FollowProfile(name:"Alex Chen",timestamp:1,eventID:"fixture")
            }
            return
        }
        #endif
        if !followsLoaded,
           let events = try? await query(["kinds":[3],"authors":[account],"limit":5]),
           !Task.isCancelled, (try? checkContext()) != nil, !followsLoaded,
           let latest = events.filter({ $0.kind == 3 && $0.pubkey == account &&
               $0.created_at <= Int(Date().timeIntervalSince1970)+300 && Identity.verify($0)
           }).max(by:{ $0.created_at < $1.created_at }),
           latest.created_at > (local.follows?.created_at ?? 0) {
            local.follows = latest
            try? save()
        }
        let keys = matchingFollows("")
        for start in stride(from:0,to:keys.count,by:200) {
            let batch = Array(keys.dropFirst(start).prefix(200))
            guard !Task.isCancelled, (try? checkContext()) != nil else { return }
            let events: [NostrEvent]
            do {
                events = try await query(["kinds":[0],"authors":batch,"limit":500])
            } catch is CancellationError {
                return
            } catch {
                continue
            }
            guard !Task.isCancelled, (try? checkContext()) != nil else { return }
            let current = Set(follows)
            let allowed = Set(batch).intersection(current)
            var profiles = local.profiles.filter { current.contains($0.key) }
            for event in events where event.kind == 0 && allowed.contains(event.pubkey) &&
                event.created_at <= Int(Date().timeIntervalSince1970)+300 &&
                event.content.utf8.count <= 16384 && Identity.verify(event) {
                if let old = profiles[event.pubkey], old.timestamp > event.created_at ||
                    (old.timestamp == event.created_at && old.eventID <= event.id) { continue }
                guard let fields = try? JSONSerialization.jsonObject(with:Data(event.content.utf8)) as? [String:Any] else { continue }
                let name = ["display_name","displayName","name"].compactMap {
                    FollowProfile.clean(fields[$0] as? String)
                }.first
                profiles[event.pubkey] = FollowProfile(name:name,timestamp:event.created_at,eventID:event.id)
            }
            local.profiles = profiles
            try? save()
        }
    }
}
