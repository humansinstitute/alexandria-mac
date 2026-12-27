import CryptoKit
import Foundation
import P256K
import Security

public enum AlexandriaError: LocalizedError {
  case invalid(String)
  public var errorDescription: String? {
    if case .invalid(let message) = self { return message }
    return "Alexandria operation failed."
  }
}
public final class Identity {
  private var secret: Data
  private let remote: RemoteSigner?
  public static var authorizationHandler: (@Sendable (URL) -> Void)?
  public var isRemote: Bool { remote != nil }
  public let publicKey: String
  public var npub: String { NostrKeys.npub(publicKeyHex: publicKey)! }
  public init(_ input: String) throws {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = NostrKeys.secretKey(nsec: text) ?? Data(hex: text), data.count == 32,
      data.contains(where: { $0 != 0 }), Array(data).lexicographicallyPrecedes(NostrKeys.order)
    else { throw AlexandriaError.invalid("Enter a valid nsec or 64-character secret hex key.") }
    secret = data; remote = nil
    publicKey = try Data(P256K.Schnorr.PrivateKey(dataRepresentation: data).xonly.bytes).hex
  }
  public init(remote: RemoteSigner) {
    self.remote = remote; secret = Data(); publicKey = remote.publicKey
  }
  public func signAsync(kind: Int,tags: [[String]],content: String,time: Int = Int(Date().timeIntervalSince1970)) async throws -> NostrEvent {
    if let remote { return try await remote.sign(.init(kind:kind,tags:tags,content:content,createdAt:time)) }
    return try sign(kind:kind,tags:tags,content:content,time:time)
  }
  public func encryptAsync(_ data: Data,peer: String? = nil) async throws -> String {
    if let remote {
      guard let string = String(data:data,encoding:.utf8) else { throw AlexandriaError.invalid("Signer payload must be UTF-8") }
      return try await remote.encrypt(string,peer:peer ?? publicKey)
    }
    return try NIP44.encrypt(data,key:conversationKey(peerPublicKey:peer))
  }
  public func decryptAsync(_ payload: String,peer: String? = nil) async throws -> Data {
    if let remote { return Data(try await remote.decrypt(payload,peer:peer ?? publicKey).utf8) }
    return try NIP44.decrypt(payload,key:conversationKey(peerPublicKey:peer))
  }
  deinit { secret.resetBytes(in: 0..<secret.count) }
  public func sign(
    kind: Int, tags: [[String]], content: String, time: Int = Int(Date().timeIntervalSince1970)
  ) throws -> NostrEvent {
    guard remote == nil else { throw AlexandriaError.invalid("External signer requires asynchronous approval") }
    let template = NostrEventTemplate(kind: kind, tags: tags, content: content, createdAt: time)
    let id = NostrSerialization.eventId(pubkey: publicKey, template: template)
    var digest = Array(Data(hex: id)!)
    var aux = Array(try Self.random(32))
    let signature = try P256K.Schnorr.PrivateKey(dataRepresentation: secret).signature(
      message: &digest, auxiliaryRand: &aux)
    return NostrEvent(
      id: id, pubkey: publicKey, created_at: time, kind: kind, tags: tags, content: content,
      sig: Data(signature.dataRepresentation).hex)
  }
  public static func verify(_ event: NostrEvent) -> Bool {
    guard
      NostrSerialization.eventId(
        pubkey: event.pubkey,
        template: .init(
          kind: event.kind, tags: event.tags, content: event.content, createdAt: event.created_at))
        == event.id,
      let pub = Data(hex: event.pubkey), pub.count == 32, let sig = Data(hex: event.sig),
      sig.count == 64,
      let signature = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: sig),
      let hash = Data(hex: event.id)
    else { return false }
    var digest = Array(hash)
    return P256K.Schnorr.XonlyKey(dataRepresentation: pub).isValid(signature, for: &digest)
  }
  private func validatedPeer(_ hex: String) throws -> Data {
    guard let bytes = Data(hex: hex), bytes.count == 32 else { throw AlexandriaError.invalid("Invalid recipient key") }
    return bytes
  }
  public func conversationKey(peerPublicKey: String? = nil) throws -> Data {
    guard remote == nil else { throw AlexandriaError.invalid("External signer does not expose encryption keys") }
    let key = try P256K.KeyAgreement.PrivateKey(dataRepresentation: secret)
    let peer = try P256K.KeyAgreement.PublicKey(
      dataRepresentation: Data([2]) + (try validatedPeer(peerPublicKey ?? publicKey)), format: .compressed)
    let shared = key.sharedSecretFromKeyAgreement(with: peer)
    return NIP44.hmac(Data("nip44-v2".utf8), Data(shared.bytes).suffix(32))
  }
  public func save() throws {
    if remote != nil {
      let active = try JSONSerialization.data(withJSONObject:["remote":publicKey])
      try KeyStore.write(active,account:"identity"); return
    }
    try KeyStore.write(secret, account: "identity.\(publicKey)")
    try KeyStore.write(secret, account: "identity")
  }
  public static func create() throws -> Identity {
    for _ in 0..<128 { if let identity = try? Identity(random(32).hex) { return identity } }
    throw AlexandriaError.invalid("Could not create a secure identity")
  }
  public func backupSecret() -> String { secret.hex }
  public static func load(publicKey: String) throws -> Identity? {
    guard Data(hex: publicKey)?.count == 32 else { throw AlexandriaError.invalid("Invalid identity") }
    if let data = try KeyStore.read(account: "identity.\(publicKey)") { return try Identity(data.hex) }
    if let remote = try RemoteSigner.restore(publicKey:publicKey,authURL:{ url in Identity.authorizationHandler?(url) }) { return Identity(remote:remote) }
    return nil
  }
  public static func load() throws -> Identity? {
    guard let data = try KeyStore.read(account:"identity") else { return nil }
    if data.count == 32 { return try Identity(data.hex) }
    guard let json = try JSONSerialization.jsonObject(with:data) as? [String:String], let key = json["remote"], let remote = try RemoteSigner.restore(publicKey:key,authURL:{ url in Identity.authorizationHandler?(url) }) else { throw AlexandriaError.invalid("External signer session is unavailable; reconnect your signer") }
    return Identity(remote:remote)
  }
  public static func random(_ count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
      throw AlexandriaError.invalid("Secure random unavailable.")
    }
    return Data(bytes)
  }
}
public enum KeyStore {
  static func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.wingmanbefree.alexandria", kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: false,
    ]
  }
  public static func read(account: String) throws -> Data? {
    var q = query(account)
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else {
      throw AlexandriaError.invalid("Keychain is unavailable. Unlock this device.")
    }
    return data
  }
  public static func write(_ data: Data, account: String) throws {
    let q = query(account)
    var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var add = q
      add[kSecValueData as String] = data
      add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else {
      throw AlexandriaError.invalid("Could not securely save to Keychain.")
    }
  }
  public static func knownPublicKeys() throws -> [String] {
    var q = query(""); q.removeValue(forKey:kSecAttrAccount as String)
    q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitAll
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary,&result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let items = result as? [[String:Any]] else { throw AlexandriaError.invalid("Identity list is unavailable. Unlock this device.") }
    return Array(Set(items.compactMap { item -> String? in
      guard let account = item[kSecAttrAccount as String] as? String else { return nil }
      let prefix = account.hasPrefix("identity.") ? "identity." : account.hasPrefix("nip46.") ? "nip46." : ""
      guard !prefix.isEmpty else { return nil }; let key = String(account.dropFirst(prefix.count))
      return Data(hex:key)?.count == 32 ? key : nil
    })).sorted()
  }
  public static func delete(account: String) throws {
    let status = SecItemDelete(query(account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw AlexandriaError.invalid("Could not remove Keychain item.")
    }
  }
}
