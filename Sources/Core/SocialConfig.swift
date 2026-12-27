import Foundation

/// Lossless JSON representation keeps Android fields this client does not yet edit.
public enum SocialJSON: Codable, Equatable, Sendable {
  case object([String:SocialJSON]), array([SocialJSON]), string(String), number(Int64), decimal(Double), bool(Bool), null
  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() { self = .null } else if let x = try? c.decode(Bool.self) { self = .bool(x) } else if let x = try? c.decode(Int64.self) { self = .number(x) } else if let x = try? c.decode(Double.self) { self = .decimal(x) } else if let x = try? c.decode(String.self) { self = .string(x) } else if let x = try? c.decode([SocialJSON].self) { self = .array(x) } else { self = .object(try c.decode([String:SocialJSON].self)) }
  }
  public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); switch self { case .object(let x): try c.encode(x); case .array(let x): try c.encode(x); case .string(let x): try c.encode(x); case .number(let x): try c.encode(x); case .decimal(let x): try c.encode(x); case .bool(let x): try c.encode(x); case .null: try c.encodeNil() } }
  public var object: [String:SocialJSON] { if case .object(let x) = self { return x }; return [:] }
  public var array: [SocialJSON] { if case .array(let x) = self { return x }; return [] }
  public var integer: Int64 { if case .number(let x) = self { return x }; return 0 }
  public var string: String? { if case .string(let x) = self { return x }; return nil }
  var kotlin: String { switch self { case .object(let x): return "{" + x.keys.sorted().map { $0 + "=" + x[$0]!.kotlin }.joined(separator:", ") + "}"; case .array(let x): return "[" + x.map(\.kotlin).joined(separator:", ") + "]"; case .string(let x): return x; case .number(let x): return String(x); case .decimal(let x): return String(x); case .bool(let x): return x ? "true" : "false"; case .null: return "null" } }
}
public struct SocialConfig: Codable, Equatable, Sendable {
  public var fields: [String:SocialJSON]
  public init() { fields = ["v":.number(1)] }
  public init(data: Data) throws {
    fields = try JSONDecoder().decode([String:SocialJSON].self,from:data)
    guard fields["v"]?.integer ?? 1 == 1 else { throw AlexandriaError.invalid("Unsupported social config version.") }
    fields["v"] = .number(1)
  }
  public init(from decoder: Decoder) throws { fields = try decoder.singleValueContainer().decode([String:SocialJSON].self); guard fields["v"]?.integer ?? 1 == 1 else { throw AlexandriaError.invalid("Unsupported social config version.") } }
  public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
  public func data() throws -> Data { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]; return try encoder.encode(fields) }
  public func map(collection: String) -> [String:SocialJSON] { fields[collection]?.object ?? [:] }
  public mutating func set(collection: String, key: String, value: [String:Any]) throws {
    let encoded = try JSONSerialization.data(withJSONObject:value)
    let item = try JSONDecoder().decode(SocialJSON.self,from:encoded)
    var map = self.map(collection:collection); map[key] = item; fields[collection] = .object(map)
  }
  public mutating func setSettings(value: [String:Any], updatedAt: Int64) throws {
    let encoded = try JSONSerialization.data(withJSONObject:["value":value,"updatedAt":updatedAt]); fields["settings"] = try JSONDecoder().decode(SocialJSON.self,from:encoded)
  }
  public func merged(with other: SocialConfig) -> SocialConfig {
    var result = self
    func newer(_ a: SocialJSON, _ b: SocialJSON, type: String, stamp: String) -> SocialJSON {
      let at = a.object[stamp]?.integer ?? 0, bt = b.object[stamp]?.integer ?? 0
      if at != bt { return bt > at ? b : a }
      return Self.render(a,type:type).utf16.lexicographicallyPrecedes(Self.render(b,type:type).utf16) ? b : a
    }
    if let b = other.fields["settings"] { result.fields["settings"] = fields["settings"].map { newer($0,b,type:"StampedSettings",stamp:"updatedAt") } ?? b }
    let types = ["groups":"Group","shelves":"Shelf","reviews":"Review","activity":"StampedAudience","publications":"Publication"]
    for (collection,type) in types {
      var values = map(collection:collection)
      for (key,b) in other.map(collection:collection) {
        guard let a = values[key] else { values[key] = b; continue }
        if collection != "publications" { values[key] = newer(a,b,type:type,stamp:"updatedAt"); continue }
        let ao = a.object, bo = b.object
        let ar = ao["recovered"] == .bool(true), br = bo["recovered"] == .bool(true)
        var chosen = (ar != br ? (ar ? b : a) : newer(a,b,type:type,stamp:"at")).object
        for field in ["objectId","coverUrl","summary","linkUrl"] where chosen[field] == nil || chosen[field] == .null { chosen[field] = [ao[field],bo[field]].compactMap{$0}.first(where:{$0 != .null}) }
        if ar == br {
          for (field,limit) in [("everRecipients",Int.max),("publicEventIds",50),("rumorIds",2000)] {
            var list = (ao[field]?.array ?? []) + (bo[field]?.array ?? [])
            if field == "everRecipients" { list += (ao["recipients"]?.array ?? []) + (bo["recipients"]?.array ?? []) }
            var unique: [SocialJSON] = []; for item in list where !unique.contains(item) { unique.append(item) }
            chosen[field] = .array(limit == Int.max ? unique : Array(unique.suffix(limit)))
          }
        }
        values[key] = .object(chosen)
      }
      result.fields[collection] = .object(values)
    }
    // Preserve unknown top-level fields rather than erase newer Android data.
    for (key,value) in other.fields where result.fields[key] == nil { result.fields[key] = value }
    result.fields["v"] = .number(1); return result
  }
  /// Kotlin data-class toString is the live Android equal-stamp tie breaker (not JSON).
  static func render(_ value: SocialJSON, type: String) -> String {
    let o = value.object
    let schemas: [String:[String]] = [
      "Audience":["kind","groupId"], "BookRef":["isbn","sha256"],
      "StampedSettings":["value","updatedAt"],
      "SocialSettings":["relays","shelfDefault","activityDefault","reviewDefault","fileDefault","discoverable","discoveryName"],
      "StampedAudience":["audience","updatedAt"],"Group":["id","name","members","updatedAt","deleted"],
      "Shelf":["id","name","books","audience","updatedAt","deleted"],
      "Review":["id","book","bookTitle","bookAuthors","rating","text","spoiler","audience","createdAt","updatedAt","deleted"],
      "Publication":["key","audience","recipients","publicEventIds","rumorIds","address","at","everRecipients","withdrawn","objectId","bookSha256","retractPending","recovered","pending","coverUrl","summary","linkUrl"]]
    guard let keys = schemas[type] else { return value.kotlin }
    func defaultValue(_ key: String) -> SocialJSON {
      if ["deleted","spoiler","withdrawn","retractPending","recovered","pending","discoverable"].contains(key) { return .bool(false) }
      if ["members","books","bookAuthors","recipients","publicEventIds","rumorIds","everRecipients"].contains(key) { return .array([]) }
      if key == "relays" { return .array([.string("wss://relay.primal.net")]) }
      if key.hasSuffix("Default") { return .object(["kind":.string("private")]) }
      if key == "kind" { return .string("private") }; if key == "text" { return .string("") }
      if key == "updatedAt" { return .number(0) }; if key == "value" { return .object([:]) }
      return .null
    }
    let content = keys.map { key -> String in
      let v = o[key] ?? defaultValue(key)
      let nested = key == "value" ? "SocialSettings" : key == "book" ? "BookRef" : (key == "audience" || key.hasSuffix("Default")) ? "Audience" : nil
      return key + "=" + (nested != nil && v != .null ? render(v,type:nested!) : v.kotlin)
    }.joined(separator:", ")
    return type + "(" + content + ")"
  }
}
public enum SocialEnvelope {
  private struct Content: Codable { var v = 1; var compression = "gzip"; var chunks: [String] }
  public static func seal(_ config: SocialConfig, identity: Identity) throws -> NostrEvent {
    let data = try config.data(); guard data.count <= 16 * 1024 * 1024 else { throw AlexandriaError.invalid("Social settings too large.") }
    let packed = Array(try gzip(data).base64EncodedString().utf8); var chunks: [String] = []
    let key = try identity.conversationKey()
    for start in stride(from:0,to:packed.count,by:60000) { chunks.append(try NIP44.encrypt(Data(packed[start..<min(start+60000,packed.count)]),key:key)) }
    guard (1...32).contains(chunks.count) else { throw AlexandriaError.invalid("Social settings exceed chunk bound.") }
    let content = String(data:try JSONEncoder().encode(Content(chunks:chunks)),encoding:.utf8)!
    return try identity.sign(kind:30078,tags:[["d","org.wingman.alexandria.social.v1"],["encrypted","nip44"]],content:content)
  }
  public static func open(_ event: NostrEvent, identity: Identity) throws -> SocialConfig {
    guard event.kind == 30078, event.pubkey == identity.publicKey, event.tags.contains(["d","org.wingman.alexandria.social.v1"]), event.tags.contains(["encrypted","nip44"]), Identity.verify(event) else { throw AlexandriaError.invalid("Social replica is not ours.") }
    let c = try JSONDecoder().decode(Content.self,from:Data(event.content.utf8))
    guard c.v == 1, c.compression == "gzip", (1...32).contains(c.chunks.count) else { throw AlexandriaError.invalid("Unsupported social replica.") }
    let key = try identity.conversationKey(); var clear = Data()
    for chunk in c.chunks { let part = try NIP44.decrypt(chunk,key:key); guard part.count <= 60000 else { throw AlexandriaError.invalid("Oversized social replica chunk.") }; clear += part }
    guard let packed = Data(base64Encoded:clear) else { throw AlexandriaError.invalid("Invalid social replica encoding.") }
    let data = try gzip(packed,decompress:true); guard data.count <= 16 * 1024 * 1024 else { throw AlexandriaError.invalid("Social replica decompression exceeds limit.") }
    return try SocialConfig(data:data)
  }
  public static func sealAsync(_ config: SocialConfig, identity: Identity) async throws -> NostrEvent {
    let data = try config.data(); guard data.count <= 16 * 1024 * 1024 else { throw AlexandriaError.invalid("Social settings too large.") }
    let packed = Array(try gzip(data).base64EncodedString().utf8); var chunks: [String] = []
    for start in stride(from:0,to:packed.count,by:60000) { chunks.append(try await identity.encryptAsync(Data(packed[start..<min(start+60000,packed.count)]))) }
    guard (1...32).contains(chunks.count) else { throw AlexandriaError.invalid("Social settings exceed chunk bound.") }
    let content = String(data:try JSONEncoder().encode(Content(chunks:chunks)),encoding:.utf8)!
    return try await identity.signAsync(kind:30078,tags:[["d","org.wingman.alexandria.social.v1"],["encrypted","nip44"]],content:content)
  }
  public static func openAsync(_ event: NostrEvent, identity: Identity) async throws -> SocialConfig {
    guard event.kind == 30078, event.pubkey == identity.publicKey, event.tags.contains(["d","org.wingman.alexandria.social.v1"]), event.tags.contains(["encrypted","nip44"]), Identity.verify(event) else { throw AlexandriaError.invalid("Social replica is not ours.") }
    let c = try JSONDecoder().decode(Content.self,from:Data(event.content.utf8))
    guard c.v == 1, c.compression == "gzip", (1...32).contains(c.chunks.count) else { throw AlexandriaError.invalid("Unsupported social replica.") }
    var clear = Data()
    for chunk in c.chunks { let part = try await identity.decryptAsync(chunk); guard part.count <= 60000 else { throw AlexandriaError.invalid("Oversized social replica chunk.") }; clear += part }
    guard let packed = Data(base64Encoded:clear) else { throw AlexandriaError.invalid("Invalid social replica encoding.") }
    let data = try gzip(packed,decompress:true); guard data.count <= 16 * 1024 * 1024 else { throw AlexandriaError.invalid("Social replica decompression exceeds limit.") }
    return try SocialConfig(data:data)
  }
}
