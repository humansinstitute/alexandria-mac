import Foundation

/// Bounded NIP-01 operations. Each operation owns its socket and closes it on timeout/cancellation.
public actor SocialRelay {
  public init() {}
  public static func validURL(_ value: String) -> Bool {
    guard let c = URLComponents(string:value), c.scheme == "wss", let host = c.host?.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".")), !host.isEmpty, !host.hasSuffix(".fips"), c.user == nil, c.password == nil, c.fragment == nil else { return false }; return true
  }
  private func socket(_ relay: String) throws -> URLSessionWebSocketTask {
    guard Self.validURL(relay), let url = URL(string:relay) else { throw AlexandriaError.invalid("Relay must use wss without credentials.") }
    let task = URLSession.shared.webSocketTask(with:url); task.maximumMessageSize = 256 * 1024; task.resume(); return task
  }
  private func send(_ value: Any, to socket: URLSessionWebSocketTask) async throws {
    let data = try JSONSerialization.data(withJSONObject:value,options:[.withoutEscapingSlashes]); try await socket.send(.data(data))
  }
  private func receive(_ socket: URLSessionWebSocketTask) async throws -> [Any] {
    let message = try await socket.receive(); let data: Data
    switch message { case .data(let d): data = d; case .string(let s): data = Data(s.utf8); @unknown default: throw AlexandriaError.invalid("Unknown relay frame.") }
    guard data.count <= 256 * 1024, let array = try JSONSerialization.jsonObject(with:data) as? [Any] else { throw AlexandriaError.invalid("Oversized or malformed relay frame.") }; return array
  }
  private func authenticate(_ frame: [Any], socket: URLSessionWebSocketTask, relay: String, identity: Identity?) async throws -> String? {
    guard frame.first as? String == "AUTH", frame.count >= 2, let challenge = frame[1] as? String else { return nil }
    guard challenge.utf8.count <= 4096, let identity else { throw AlexandriaError.invalid("Relay authentication requires the selected identity.") }
    let auth = try await identity.signAsync(kind:22242,tags:[["relay",relay],["challenge",challenge]],content:"")
    try await send(["AUTH",auth.jsonObject],to:socket); return auth.id
  }
  public func query(relay: String, filter: [String: Any], identity: Identity? = nil, timeout: Double = 12) async throws -> [NostrEvent] {
    try await queryPage(relay:relay,filter:filter,identity:identity,timeout:timeout).events
  }
  func queryPage(relay: String, filter: [String:Any], identity: Identity?, timeout: Double = 12) async throws -> (events:[NostrEvent], capped:Bool) {
    let socket = try socket(relay); defer { socket.cancel(with:.normalClosure,reason:nil) }
    let deadline = Task { try? await Task.sleep(nanoseconds:UInt64(max(1,min(timeout,30)) * 1_000_000_000)); socket.cancel(with:.goingAway,reason:nil) }; defer { deadline.cancel() }
    let subscription = UUID().uuidString
    var bounded = filter; bounded["limit"] = min(filter["limit"] as? Int ?? 500,500)
    try await send(["REQ",subscription,bounded],to:socket)
    var events: [NostrEvent] = []; var bytes = 0; var frames = 0; var authCount = 0; var pendingAuth: String?
    while frames < 2000 {
      try Task.checkCancellation(); let f = try await receive(socket); frames += 1
      if f.first as? String == "AUTH" { authCount += 1; guard authCount <= 3 else { throw AlexandriaError.invalid("Relay repeated authentication challenge.") }; pendingAuth = try await authenticate(f,socket:socket,relay:relay,identity:identity); continue }
      if f.first as? String == "OK", f.count >= 4, f[1] as? String == pendingAuth {
        guard f[2] as? Bool == true else { throw AlexandriaError.invalid("Relay authentication refused.") }; pendingAuth = nil; try await send(["REQ",subscription,bounded],to:socket); continue
      }
      if f.first as? String == "EOSE", f.count >= 2, f[1] as? String == subscription { return (events,events.count >= 500) }
      if f.first as? String == "CLOSED", f.count >= 3, f[1] as? String == subscription { if String(describing:f[2]).hasPrefix("auth-required:"), pendingAuth != nil { continue }; throw AlexandriaError.invalid(String(describing:f[2]).prefix(200).description) }
      guard f.first as? String == "EVENT", f.count == 3, f[1] as? String == subscription, JSONSerialization.isValidJSONObject(f[2]) else { continue }
      let data = try JSONSerialization.data(withJSONObject:f[2]); bytes += data.count
      guard bytes <= 8 * 1024 * 1024, events.count < 500 else { return (events,true) }
      guard let event = try? JSONDecoder().decode(NostrEvent.self,from:data), Identity.verify(event), Self.matches(event,filter:bounded), !events.contains(where:{$0.id == event.id}) else { continue }; events.append(event)
    }
    throw AlexandriaError.invalid("Relay exceeded query frame limit.")
  }
  public static func matches(_ event: NostrEvent, filter: [String:Any]) -> Bool {
    if let kinds = filter["kinds"] as? [Int], !kinds.contains(event.kind) { return false }
    if let authors = filter["authors"] as? [String], !authors.contains(where:{event.pubkey.hasPrefix($0)}) { return false }
    if let ids = filter["ids"] as? [String], !ids.contains(where:{event.id.hasPrefix($0)}) { return false }
    if let since = filter["since"] as? Int, event.created_at < since { return false }; if let until = filter["until"] as? Int, event.created_at > until { return false }
    for (key,value) in filter where key.hasPrefix("#") {
      guard let values = value as? [String], event.tags.contains(where:{ $0.count >= 2 && $0[0] == String(key.dropFirst()) && values.contains($0[1]) }) else { return false }
    }; return true
  }
  public func publish(event: NostrEvent, relay: String, identity: Identity? = nil) async throws -> String {
    guard Identity.verify(event) else { throw AlexandriaError.invalid("Refusing invalid signed event.") }
    let socket = try socket(relay); defer { socket.cancel(with:.normalClosure,reason:nil) }
    let deadline = Task { try? await Task.sleep(nanoseconds:12_000_000_000); socket.cancel(with:.goingAway,reason:nil) }; defer { deadline.cancel() }
    try await send(["EVENT",event.jsonObject],to:socket); var authCount = 0; var pendingAuth: String?
    for _ in 0..<100 {
      try Task.checkCancellation(); let f = try await receive(socket)
      if f.first as? String == "AUTH" { authCount += 1; guard authCount <= 3 else { throw AlexandriaError.invalid("Repeated relay authentication.") }; pendingAuth = try await authenticate(f,socket:socket,relay:relay,identity:identity); continue }
      if f.first as? String == "OK", f.count >= 4, f[1] as? String == pendingAuth {
        guard f[2] as? Bool == true else { throw AlexandriaError.invalid("Relay authentication refused.") }; pendingAuth = nil; try await send(["EVENT",event.jsonObject],to:socket); continue
      }
      if f.first as? String == "OK", f.count >= 4, f[1] as? String == event.id {
        if f[2] as? Bool == false, String(describing:f[3]).hasPrefix("auth-required:"), pendingAuth != nil { continue }
        guard f[2] as? Bool == true else { throw AlexandriaError.invalid("rejected:" + String(describing:f[3]).prefix(200)) }; return "ok"
      }
    }; throw AlexandriaError.invalid("No relay acknowledgement.")
  }
}
public struct SocialDelivery: Codable, Equatable, Sendable {
  public var event: NostrEvent
  public var relays: [String]
  public var recipient: String?
  public var status: [String:String] = [:]
  public init(event: NostrEvent, relays: [String], recipient: String? = nil) { self.event = event; self.relays = Array(Set(relays)).sorted(); self.recipient = recipient }
  public var delivered: Bool { status.values.contains("ok") }
}
public struct SocialOutboxItem: Codable, Equatable, Identifiable, Sendable {
  public var id: String = UUID().uuidString
  public var label: String
  public var key: String?
  public var generation: Int64
  public var revision: String?
  public var deliveries: [SocialDelivery]
  public var attempts: Int = 0
  public var cancelled: Bool = false
  public var holdReason: String?
  public var createdAt: Int = Int(Date().timeIntervalSince1970)
  public var lastError: String?
  public var delivered: Int { deliveries.filter(\.delivered).count }
  public var done: Bool { cancelled || attempts >= 8 || deliveries.allSatisfy { d in d.relays.allSatisfy { d.status[$0] == "ok" || d.status[$0]?.hasPrefix("rejected:") == true } } }
}
public actor SocialOutbox {
  private var records: [SocialOutboxItem]
  private let file: URL
  private let relay = SocialRelay()
  private var flushing = false
  public init(directory: URL) throws {
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    file = directory.appendingPathComponent("social-outbox.json")
    if FileManager.default.fileExists(atPath:file.path) { let data = try Data(contentsOf:file); guard data.count <= 32 * 1024 * 1024 else { throw AlexandriaError.invalid("Social outbox exceeds storage limit.") }; records = try JSONDecoder().decode([SocialOutboxItem].self,from:data) } else { records = [] }
  }
  private func save() throws { try JSONEncoder().encode(records).write(to:file,options:[.atomic,.completeFileProtection]) }
  public func items() -> [SocialOutboxItem] { records }
  /// Explicit local cleanup only. Does not retract publications or remove their synced bookkeeping.
  /// Failed deliveries which could be retried remain, even after their automatic attempt limit.
  @discardableResult public func removeCompleted() throws -> Int {
    guard !flushing else { throw AlexandriaError.invalid("Wait for delivery attempts to finish before removing completed records.") }
    let old = records
    records.removeAll { item in
      item.cancelled || (!item.deliveries.isEmpty && item.deliveries.allSatisfy { delivery in
        !delivery.relays.isEmpty && delivery.relays.allSatisfy { relay in
          delivery.status[relay] == "ok" || delivery.status[relay]?.hasPrefix("rejected:") == true
        }
      })
    }
    do { try save() } catch { records = old; throw error }
    return old.count - records.count
  }
  @discardableResult public func enqueue(label: String, key: String? = nil, generation: Int64 = 0, revision: String? = nil, deliveries: [SocialDelivery]) throws -> String {
    guard !deliveries.isEmpty, deliveries.count <= 501, deliveries.allSatisfy({ !$0.relays.isEmpty && $0.relays.count <= 8 && $0.relays.allSatisfy(SocialRelay.validURL) && Identity.verify($0.event) }) else { throw AlexandriaError.invalid("Invalid or undeliverable social publication.") }
    let item = SocialOutboxItem(label:label,key:key,generation:generation,revision:revision,deliveries:deliveries)
    var next = records; if let key { for i in next.indices where next[i].key == key && next[i].generation < generation { next[i].cancelled = true } }
    next.append(item)
    guard try JSONEncoder().encode(next).count <= 32 * 1024 * 1024, next.count <= 1000 else { throw AlexandriaError.invalid("Outbox full. Remove completed entries before sharing.") }
    let old = records; records = next; do { try save() } catch { records = old; throw error }; return item.id
  }
  public func cancel(key: String) throws { for i in records.indices where records[i].key == key { records[i].cancelled = true }; try save() }
  public func retry(id: String) throws { guard let i = records.firstIndex(where:{$0.id == id}), !records[i].cancelled else { return }; records[i].attempts = 0; records[i].lastError = nil; for j in records[i].deliveries.indices { records[i].deliveries[j].status = records[i].deliveries[j].status.filter { $0.value == "ok" } }; try save() }
  /// nil recipients means audience data has not been refreshed: all encrypted deliveries are held.
  public func flush(identity: Identity, allowedRecipients: Set<String>? = nil, revisions: [String:String] = [:], audiences: [String:Set<String>]? = nil, publisher: (@Sendable (NostrEvent,String,Identity) async throws -> String)? = nil) async throws {
    guard !flushing else { return }; flushing = true; defer { flushing = false }
    let ids = records.filter { !$0.done }.map(\.id)
    for id in ids {
      try Task.checkCancellation(); guard let i = records.firstIndex(where:{$0.id == id}), !records[i].done else { continue }
      if let revision = records[i].revision {
        guard let key = records[i].key, let current = revisions[key] else { records[i].holdReason = "Current sharing revision is unavailable. Refresh private configuration before retrying."; try save(); continue }
        if revision != current { records[i].cancelled = true; try save(); continue }
      }
      let privateDelivery = records[i].deliveries.contains(where:{$0.recipient != nil})
      if privateDelivery, allowedRecipients == nil { records[i].holdReason = "Refresh follows and groups before private delivery."; try save(); continue }
      if privateDelivery, let key = records[i].key, audiences?[key] == nil { records[i].holdReason = "Original item audience binding is unavailable. Delivery is held; a global follow or group list cannot authorize this item."; try save(); continue }
      records[i].holdReason = nil; records[i].attempts += 1; try save()
      for j in records[i].deliveries.indices {
        if let recipient = records[i].deliveries[j].recipient, recipient != identity.publicKey, (records[i].key != nil ? records[i].key.flatMap { audiences?[$0] } : allowedRecipients)?.contains(recipient) != true { for r in records[i].deliveries[j].relays { records[i].deliveries[j].status[r] = "rejected:recipient removed from audience" }; try save(); continue }
        for r in records[i].deliveries[j].relays {
          guard !records[i].cancelled else { break }; let status = records[i].deliveries[j].status[r]
          if status == "ok" || status?.hasPrefix("rejected:") == true { continue }
          do { let outcome: String
            if let publisher { outcome = try await publisher(records[i].deliveries[j].event,r,identity) } else { outcome = try await relay.publish(event:records[i].deliveries[j].event,relay:r,identity:identity) }; if !records[i].cancelled { records[i].deliveries[j].status[r] = outcome } }
          catch { let message = error.localizedDescription; records[i].deliveries[j].status[r] = message.hasPrefix("rejected:") ? message : "failed:" + message; records[i].lastError = message }
          try save()
        }
      }
    }
  }
}
