import Foundation

public struct SocialBook: Codable, Equatable, Sendable {
  public var title: String
  public var authors: [String]
  public var isbn: String?
  public init(title: String, authors: [String], isbn: String? = nil) {
    self.title = String(title.prefix(500)); self.authors = Array(authors.prefix(10)).map { String($0.prefix(200)) }; self.isbn = SocialISBN.normalize(isbn)
  }
}
public enum SocialISBN {
  public static func normalize(_ raw: String?) -> String? {
    guard var s = raw?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    for prefix in ["urn:isbn:", "isbn:", "isbn"] where s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) }
    s = s.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
    let chars = Array(s)
    if chars.count == 13, s.hasPrefix("978") || s.hasPrefix("979"), chars.allSatisfy({ $0.isASCII && $0.isNumber }) {
      return chars.enumerated().reduce(0) { $0 + $1.element.wholeNumberValue! * ($1.offset % 2 == 0 ? 1 : 3) } % 10 == 0 ? s : nil
    }
    if chars.count == 10, chars.prefix(9).allSatisfy({ $0.isASCII && $0.isNumber }), chars[9] == "x" || (chars[9].isASCII && chars[9].isNumber) {
      guard chars.enumerated().reduce(0, { $0 + ($1.element == "x" ? 10 : $1.element.wholeNumberValue!) * (10 - $1.offset) }) % 11 == 0 else { return nil }
      let body = "978" + s.prefix(9)
      let sum = body.enumerated().reduce(0) { $0 + $1.element.wholeNumberValue! * ($1.offset % 2 == 0 ? 1 : 3) }
      return body + String((10 - sum % 10) % 10)
    }
    return nil
  }
}
public struct SocialBookReference: Codable, Equatable, Sendable {
  public let isbn: String?
  public let sha256: String?
  public init(isbn: String? = nil, sha256: String? = nil) throws {
    guard isbn != nil || sha256 != nil, isbn == nil || SocialISBN.normalize(isbn) == isbn, sha256 == nil || SocialGiftWrap.validHex(sha256!, bytes: 32) else { throw AlexandriaError.invalid("Invalid book reference.") }
    self.isbn = isbn; self.sha256 = sha256
  }
  public var externalId: String { isbn.map { "isbn:" + $0 } ?? "alexandria:epub:sha256:" + sha256! }
  public var externalKind: String { isbn == nil ? "alexandria:epub" : "isbn" }
  public static func parse(_ value: String) -> SocialBookReference? {
    if value.hasPrefix("isbn:") { return try? .init(isbn: String(value.dropFirst(5))) }
    if value.hasPrefix("alexandria:epub:sha256:") { return try? .init(sha256: String(value.dropFirst(23))) }
    return nil
  }
}
public struct SocialRumor: Codable, Equatable, Sendable {
  public let id: String
  public let pubkey: String
  public let created_at: Int
  public let kind: Int
  public let tags: [[String]]
  public let content: String
  public init(template: NostrEventTemplate, pubkey: String) {
    self.id = NostrSerialization.eventId(pubkey: pubkey, template: template); self.pubkey = pubkey
    created_at = template.createdAt; kind = template.kind; tags = template.tags; content = template.content
  }
  public func tag(_ name: String) -> String? { tags.first { $0.count >= 2 && $0[0] == name }?[1] }
  public var template: NostrEventTemplate { .init(kind: kind, tags: tags, content: content, createdAt: created_at) }
}
public enum SocialGiftWrap {
  public static func validHex(_ text: String, bytes: Int) -> Bool { text.utf8.count == bytes * 2 && Data(hex: text)?.count == bytes }
  private static func past(_ now: Int) throws -> Int { now - Int(try Identity.random(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 172800) }
  public static func wrap(template: NostrEventTemplate, author: Identity, recipient: String, now: Int = Int(Date().timeIntervalSince1970), expiration: Int? = nil) throws -> NostrEvent {
    guard validHex(recipient, bytes: 32) else { throw AlexandriaError.invalid("Invalid recipient.") }
    let rumor = SocialRumor(template: template, pubkey: author.publicKey)
    let bytes = try JSONEncoder().encode(rumor)
    guard bytes.count <= 65536 else { throw AlexandriaError.invalid("Item exceeds private sharing size limit.") }
    let exp = expiration.map { [["expiration", String($0)]] } ?? []
    let seal = try author.sign(kind: 13, tags: exp, content: NIP44.encrypt(bytes, key: author.conversationKey(peerPublicKey: recipient)), time: past(now))
    let ephemeral = try Identity(Identity.random(32).hex)
    return try ephemeral.sign(kind: 1059, tags: [["p", recipient]] + exp, content: NIP44.encrypt(JSONEncoder().encode(seal), key: ephemeral.conversationKey(peerPublicKey: recipient)), time: past(now))
  }
  public static func unwrap(_ event: NostrEvent, identity: Identity, now: Int = Int(Date().timeIntervalSince1970)) throws -> SocialRumor {
    guard event.kind == 1059, event.content.utf8.count <= 160000, Identity.verify(event), event.tags.filter({ $0.count >= 2 && $0[0] == "p" }).map({ $0[1] }) == [identity.publicKey] else { throw AlexandriaError.invalid("Invalid gift wrap or recipient.") }
    let sealData = try NIP44.decrypt(event.content, key: identity.conversationKey(peerPublicKey: event.pubkey))
    let seal = try JSONDecoder().decode(NostrEvent.self, from: sealData)
    guard seal.kind == 13, Identity.verify(seal), seal.tags.allSatisfy({ !$0.isEmpty && $0[0] == "expiration" }) else { throw AlexandriaError.invalid("Invalid gift wrap seal.") }
    let expiries = (seal.tags + event.tags).compactMap { $0.count >= 2 && $0[0] == "expiration" ? Int($0[1]) : nil }
    guard !expiries.contains(where: { $0 < now }) else { throw AlexandriaError.invalid("Expired gift wrap.") }
    let data = try NIP44.decrypt(seal.content, key: identity.conversationKey(peerPublicKey: seal.pubkey))
    guard data.count <= 65536, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object["sig"] == nil else { throw AlexandriaError.invalid("Malformed rumor.") }
    let rumor = try JSONDecoder().decode(SocialRumor.self, from: data)
    guard rumor.pubkey == seal.pubkey, validHex(rumor.pubkey, bytes: 32), rumor.id == NostrSerialization.eventId(pubkey: rumor.pubkey, template: rumor.template), rumor.created_at <= now + 600, [5,15,1111,30078].contains(rumor.kind) else { throw AlexandriaError.invalid("Invalid rumor author, id, kind or time.") }
    return rumor
  }
  public static func wrapAsync(template: NostrEventTemplate, author: Identity, recipient: String, now: Int = Int(Date().timeIntervalSince1970), expiration: Int? = nil) async throws -> NostrEvent {
    guard validHex(recipient, bytes: 32) else { throw AlexandriaError.invalid("Invalid recipient.") }
    let rumor = SocialRumor(template: template, pubkey: author.publicKey)
    let bytes = try JSONEncoder().encode(rumor)
    guard bytes.count <= 65536 else { throw AlexandriaError.invalid("Item exceeds private sharing size limit.") }
    let exp = expiration.map { [["expiration", String($0)]] } ?? []
    let seal = try await author.signAsync(kind: 13, tags: exp, content: await author.encryptAsync(bytes, peer: recipient), time: past(now))
    let ephemeral = try Identity(Identity.random(32).hex)
    return try ephemeral.sign(kind: 1059, tags: [["p", recipient]] + exp, content: NIP44.encrypt(JSONEncoder().encode(seal), key: ephemeral.conversationKey(peerPublicKey: recipient)), time: past(now))
  }
  public static func unwrapAsync(_ event: NostrEvent, identity: Identity, now: Int = Int(Date().timeIntervalSince1970)) async throws -> SocialRumor {
    guard event.kind == 1059, event.content.utf8.count <= 160000, Identity.verify(event), event.tags.filter({ $0.count >= 2 && $0[0] == "p" }).map({ $0[1] }) == [identity.publicKey] else { throw AlexandriaError.invalid("Invalid gift wrap or recipient.") }
    let sealData = try await identity.decryptAsync(event.content, peer: event.pubkey)
    let seal = try JSONDecoder().decode(NostrEvent.self, from: sealData)
    guard seal.kind == 13, Identity.verify(seal), seal.tags.allSatisfy({ !$0.isEmpty && $0[0] == "expiration" }) else { throw AlexandriaError.invalid("Invalid gift wrap seal.") }
    let expiries = (seal.tags + event.tags).compactMap { $0.count >= 2 && $0[0] == "expiration" ? Int($0[1]) : nil }
    guard !expiries.contains(where: { $0 < now }) else { throw AlexandriaError.invalid("Expired gift wrap.") }
    let data = try await identity.decryptAsync(seal.content, peer: seal.pubkey)
    guard data.count <= 65536, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object["sig"] == nil else { throw AlexandriaError.invalid("Malformed rumor.") }
    let rumor = try JSONDecoder().decode(SocialRumor.self, from: data)
    guard rumor.pubkey == seal.pubkey, validHex(rumor.pubkey, bytes: 32), rumor.id == NostrSerialization.eventId(pubkey: rumor.pubkey, template: rumor.template), rumor.created_at <= now + 600, [5,15,1111,30078].contains(rumor.kind) else { throw AlexandriaError.invalid("Invalid rumor author, id, kind or time.") }
    return rumor
  }
}
