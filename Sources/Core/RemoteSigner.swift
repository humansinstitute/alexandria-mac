import Foundation

public protocol NostrSigner {
  var publicKey: String { get }
  func sign(_ template: NostrEventTemplate) async throws -> NostrEvent
  func encrypt(_ plaintext: String, peer: String) async throws -> String
  func decrypt(_ payload: String, peer: String) async throws -> String
}
public struct LocalNostrSigner: NostrSigner {
  public let identity: Identity
  public var publicKey: String { identity.publicKey }
  public init(identity: Identity) { self.identity = identity }
  public func sign(_ template: NostrEventTemplate) async throws -> NostrEvent { try identity.sign(kind:template.kind,tags:template.tags,content:template.content,time:template.createdAt) }
  public func encrypt(_ plaintext: String, peer: String) async throws -> String { try NIP44.encrypt(Data(plaintext.utf8),key:identity.conversationKey(peerPublicKey:peer)) }
  public func decrypt(_ payload: String, peer: String) async throws -> String { guard let value = String(data:try NIP44.decrypt(payload,key:identity.conversationKey(peerPublicKey:peer)),encoding:.utf8) else { throw AlexandriaError.invalid("Invalid signer plaintext.") }; return value }
}
public struct BunkerConnection: Equatable, Sendable {
  public let remotePublicKey: String
  public let relays: [String]
  public let secret: String?
  public init(_ value: String) throws {
    guard value.utf8.count <= 8192, let c = URLComponents(string:value), c.scheme == "bunker", let host = c.host, SocialGiftWrap.validHex(host,bytes:32), c.user == nil, c.password == nil, c.fragment == nil, c.path.isEmpty || c.path == "/" else { throw AlexandriaError.invalid("Enter a valid bunker:// connection from your remote signer.") }
    let relays = c.queryItems?.filter{$0.name == "relay"}.compactMap(\.value) ?? []
    guard !relays.isEmpty, relays.count <= 8, relays.allSatisfy(SocialRelay.validURL) else { throw AlexandriaError.invalid("Bunker connection needs 1–8 secure relay addresses.") }
    remotePublicKey = host.lowercased(); self.relays = Array(Set(relays)).sorted(); secret = c.queryItems?.first(where:{$0.name == "secret"})?.value
  }
}
public actor RemoteSigner: NostrSigner {
  public nonisolated let publicKey: String
  private let client: Identity
  private let remotePublicKey: String
  private var relays: [String]
  private let relay = SocialRelay()
  private let authURL: (@Sendable (URL) -> Void)?
  private var active = true
  private struct Saved: Codable { var clientSecret: String; var remotePublicKey: String; var relays: [String]; var publicKey: String }
  private struct Response: Decodable { var id: String; var result: String?; var error: String? }
  private init(publicKey: String, client: Identity, remotePublicKey: String, relays: [String], authURL: (@Sendable (URL) -> Void)?) {
    self.publicKey = publicKey; self.client = client; self.remotePublicKey = remotePublicKey; self.relays = relays; self.authURL = authURL
  }
  /// Uses a temporary transport identity; the user's secret never enters this app.
  public static func connect(bunkerURL: String, authURL: (@Sendable (URL) -> Void)? = nil) async throws -> RemoteSigner {
    let connection = try BunkerConnection(bunkerURL)
    let secret = try Identity.random(32).hex; let client = try Identity(secret)
    let provisional = RemoteSigner(publicKey:connection.remotePublicKey,client:client,remotePublicKey:connection.remotePublicKey,relays:connection.relays,authURL:authURL)
    let permissions = "nip44_encrypt,nip44_decrypt," + [3,5,13,15,1059,1063,1111,9802,10050,22242,24133,27235,30000,30078].map { "sign_event:\($0)" }.joined(separator:",")
    let metadata = "{\"name\":\"Alexandria\",\"url\":\"https://zapstore.dev/apps/com.wingmanbefree.alexandria\"}"
    let result = try await provisional.request(method:"connect",params:[connection.remotePublicKey,connection.secret ?? "",permissions,metadata])
    guard result == "ack" || (connection.secret != nil && result == connection.secret) else { throw AlexandriaError.invalid("Remote signer did not acknowledge this connection.") }
    let userKey = try await provisional.request(method:"get_public_key",params:[])
    guard SocialGiftWrap.validHex(userKey,bytes:32) else { throw AlexandriaError.invalid("Remote signer returned an invalid identity.") }
    let signer = RemoteSigner(publicKey:userKey.lowercased(),client:client,remotePublicKey:connection.remotePublicKey,relays:connection.relays,authURL:authURL)
    let ping = try await signer.request(method:"ping",params:[]); guard ping == "pong" else { throw AlexandriaError.invalid("Remote signer did not respond to ping.") }
    try await signer.switchRelaysIfSupported()
    let saved = Saved(clientSecret:secret,remotePublicKey:connection.remotePublicKey,relays:await signer.currentRelays(),publicKey:userKey.lowercased())
    try KeyStore.write(JSONEncoder().encode(saved),account:"nip46." + saved.publicKey)
    return signer
  }
  public static func restore(publicKey: String, authURL: (@Sendable (URL) -> Void)? = nil) throws -> RemoteSigner? {
    guard SocialGiftWrap.validHex(publicKey,bytes:32), let data = try KeyStore.read(account:"nip46." + publicKey) else { return nil }
    let saved = try JSONDecoder().decode(Saved.self,from:data)
    guard saved.publicKey == publicKey, SocialGiftWrap.validHex(saved.remotePublicKey,bytes:32), !saved.relays.isEmpty, saved.relays.count <= 8, saved.relays.allSatisfy(SocialRelay.validURL) else { throw AlexandriaError.invalid("Invalid saved signer session.") }
    return RemoteSigner(publicKey:publicKey,client:try Identity(saved.clientSecret),remotePublicKey:saved.remotePublicKey,relays:saved.relays,authURL:authURL)
  }
  private func currentRelays() -> [String] { relays }
  private func switchRelaysIfSupported() async throws {
    // Older NIP-46 signers may reject this new optional command; retain the explicitly supplied relay set.
    guard let result = try? await request(method:"switch_relays",params:[]), result != "null" else { return }
    guard let data = result.data(using:.utf8), let updated = try? JSONDecoder().decode([String].self,from:data), !updated.isEmpty, updated.count <= 8, updated.allSatisfy(SocialRelay.validURL) else { throw AlexandriaError.invalid("Remote signer returned unsafe relays.") }; relays = updated
  }
  private func request(method: String, params: [String]) async throws -> String {
    guard active else { throw AlexandriaError.invalid("Remote signer session is disconnected.") }
    let id = UUID().uuidString; let started = Int(Date().timeIntervalSince1970)
    let payload = try JSONSerialization.data(withJSONObject:["id":id,"method":method,"params":params],options:[.withoutEscapingSlashes])
    guard payload.count <= 128 * 1024 else { throw AlexandriaError.invalid("Signer request too large.") }
    let encrypted = try NIP44.encrypt(payload,key:client.conversationKey(peerPublicKey:remotePublicKey))
    let event = try client.sign(kind:24133,tags:[["p",remotePublicKey]],content:encrypted)
    var published = false
    for url in relays { if (try? await relay.publish(event:event,relay:url,identity:client)) == "ok" { published = true } }
    guard published else { throw AlexandriaError.invalid("No signer relay accepted the request. Check your connection and retry.") }
    var seen = Set<String>()
    let deadline = Date().addingTimeInterval(90)
    while Date() < deadline {
      try Task.checkCancellation(); guard active else { throw AlexandriaError.invalid("Remote signer session disconnected.") }
      for url in relays {
        let replies = (try? await relay.query(relay:url,filter:["kinds":[24133],"authors":[remotePublicKey],"#p":[client.publicKey],"since":started - 10,"limit":100],identity:client,timeout:5)) ?? []
        for reply in replies where !seen.contains(reply.id) {
          seen.insert(reply.id)
          guard reply.kind == 24133, reply.pubkey == remotePublicKey, reply.tags.filter({$0.count >= 2 && $0[0] == "p"}).map({$0[1]}) == [client.publicKey], reply.created_at <= Int(Date().timeIntervalSince1970) + 600, reply.content.utf8.count <= 192 * 1024, Identity.verify(reply), let clear = try? NIP44.decrypt(reply.content,key:client.conversationKey(peerPublicKey:remotePublicKey)), let response = try? JSONDecoder().decode(Response.self,from:clear), response.id == id else { continue }
          if response.result == "auth_url", let value = response.error, let url = URL(string:value), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil { guard let authURL else { throw AlexandriaError.invalid("Remote signer requires browser authorization. Reconnect the signer in Settings to open its authorization page.") }; authURL(url); continue }
          if let error = response.error, !error.isEmpty { throw AlexandriaError.invalid("Remote signer refused: " + String(error.prefix(200))) }
          guard let result = response.result else { throw AlexandriaError.invalid("Remote signer returned no result.") }; return result
        }
      }
      try await Task.sleep(nanoseconds:500_000_000)
    }
    throw AlexandriaError.invalid("Remote signer timed out. Open your signer and approve the request, then retry.")
  }
  public func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
    let object: [String:Any] = ["kind":template.kind,"tags":template.tags,"content":template.content,"created_at":template.createdAt]
    let json = String(data:try JSONSerialization.data(withJSONObject:object,options:[.withoutEscapingSlashes]),encoding:.utf8)!
    let result = try await request(method:"sign_event",params:[json])
    guard let data = result.data(using:.utf8), let event = try? JSONDecoder().decode(NostrEvent.self,from:data), event.pubkey == publicKey, event.kind == template.kind, event.tags == template.tags, event.content == template.content, event.created_at == template.createdAt, Identity.verify(event) else { throw AlexandriaError.invalid("Remote signer returned a different or invalid event.") }; return event
  }
  public func encrypt(_ plaintext: String, peer: String) async throws -> String {
    guard SocialGiftWrap.validHex(peer,bytes:32), (1...65535).contains(plaintext.utf8.count) else { throw AlexandriaError.invalid("Invalid NIP-44 signer request.") }
    let result = try await request(method:"nip44_encrypt",params:[peer,plaintext])
    guard result.utf8.count <= 128 * 1024, let bytes = Data(base64Encoded:result), bytes.first == 2 else { throw AlexandriaError.invalid("Signer returned invalid NIP-44 encryption.") }; return result
  }
  public func decrypt(_ payload: String, peer: String) async throws -> String {
    guard SocialGiftWrap.validHex(peer,bytes:32), payload.utf8.count <= 128 * 1024 else { throw AlexandriaError.invalid("Invalid encrypted signer request.") }
    let result = try await request(method:"nip44_decrypt",params:[peer,payload]); guard result.utf8.count <= 65535 else { throw AlexandriaError.invalid("Signer plaintext exceeds limit.") }; return result
  }
  public func disconnect() async throws {
    active = false
    try KeyStore.delete(account:"nip46." + publicKey)
  }
}
