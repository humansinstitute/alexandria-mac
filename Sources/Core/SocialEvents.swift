import Foundation

public enum SocialEvents {
  public static let namespace = "org.wingman.alexandria"
  static func labels(_ label: String) -> [[String]] { [["L", namespace], ["l", label, namespace]] }
  static func json(_ value: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), encoding: .utf8)! }
  static func bookObject(_ book: SocialBook) -> [String: Any] { var b: [String: Any] = ["title":book.title,"authors":book.authors]; if let isbn = book.isbn { b["isbn"] = isbn }; return b }
  public static func shelf(id: String, name: String, books: [SocialBook]) -> NostrEventTemplate {
    .init(kind: 30078, tags: [["d",namespace + ".shelf.v1:" + id],["alt","Alexandria bookshelf: " + name.prefix(80)]] + labels("shelf"), content: json(["v":1,"name":String(name.prefix(200)),"books":books.prefix(500).map(bookObject)]))
  }
  public static func activity(ref: SocialBookReference, book: SocialBook, status: String, progress: Int) throws -> NostrEventTemplate {
    guard ["reading","finished"].contains(status), [0,25,50,75,100].contains(progress) else { throw AlexandriaError.invalid("Invalid coarse reading activity.") }
    return .init(kind: 30078, tags: [["d", namespace + ".reading.v1:" + ref.externalId],["i",ref.externalId],["k",ref.externalKind],["alt","Alexandria reading activity"]] + labels("reading"), content: json(["v":1,"status":status,"progress":progress,"book":bookObject(book)]))
  }
  public static func review(ref: SocialBookReference, book: SocialBook, text: String, rating: Int? = nil, spoiler: Bool = false) throws -> NostrEventTemplate {
    guard text.utf16.count <= 10000, rating == nil || (1...5).contains(rating!) else { throw AlexandriaError.invalid("Review exceeds limits.") }
    var tags = [["I",ref.externalId],["K",ref.externalKind],["i",ref.externalId],["k",ref.externalKind],["title",String(book.title.prefix(300))]]
    tags += book.authors.prefix(5).map { ["author",String($0.prefix(200))] }
    if let rating { tags.append(["rating",String(rating),"5"]) }; if spoiler { tags.append(["content-warning","spoilers"]) }
    return .init(kind: 1111, tags: tags + labels("review") + [["alt","Book review"]], content: text)
  }
  public static func reply(ref: SocialBookReference, parentId: String, parentAuthor: String, text: String) throws -> NostrEventTemplate {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf16.count <= 4000, SocialGiftWrap.validHex(parentId, bytes:32), SocialGiftWrap.validHex(parentAuthor, bytes:32) else { throw AlexandriaError.invalid("Invalid reply.") }
    return .init(kind:1111,tags:[["I",ref.externalId],["K",ref.externalKind],["e",parentId,"",parentAuthor],["k","1111"],["p",parentAuthor],["alt","Reply to a book review"]],content:text)
  }
  public static func privateFile(recipient: String, url: String, keyHex: String, nonceHex: String, cipherSHA: String, plainSHA: String, size: Int64, book: SocialBook) throws -> NostrEventTemplate {
    guard SocialGiftWrap.validHex(recipient, bytes:32), SocialGiftWrap.validHex(keyHex, bytes:32), SocialGiftWrap.validHex(nonceHex, bytes:12), SocialGiftWrap.validHex(plainSHA, bytes:32), validBlobURL(url, sha:cipherSHA), (1...209715200).contains(size) else { throw AlexandriaError.invalid("Invalid private file metadata.") }
    var tags = [["p",recipient],["file-type","application/epub+zip"],["encryption-algorithm","aes-gcm"],["decryption-key",keyHex],["decryption-nonce",nonceHex],["x",cipherSHA],["ox",plainSHA],["size",String(size)],["title",book.title]]
    tags += book.authors.map { ["author",$0] }; if let isbn = book.isbn { tags.append(["i","isbn:" + isbn]) }
    return .init(kind:15,tags:tags + labels("book"),content:url)
  }
  public static func publicFile(url: String, sha: String, size: Int64, book: SocialBook) throws -> NostrEventTemplate {
    guard validBlobURL(url,sha:sha), (1...209715200).contains(size) else { throw AlexandriaError.invalid("Invalid public file metadata.") }
    var tags = [["url",url],["m","application/epub+zip"],["x",sha],["ox",sha],["size",String(size)],["title",book.title],["alt","EPUB book: " + book.title.prefix(80)]]
    tags += book.authors.map { ["author",$0] }; if let isbn = book.isbn { tags.append(["i","isbn:" + isbn]) }
    return .init(kind:1063,tags:tags + labels("book"),content:String(book.title.prefix(300)) + " — " + book.authors.joined(separator:", ").prefix(300))
  }
  public static func validBlobURL(_ value: String, sha: String) -> Bool {
    guard SocialGiftWrap.validHex(sha,bytes:32), let u = URLComponents(string:value), u.scheme == "https", u.host != nil, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil else { return false }
    return u.path.split(separator:"/").last?.split(separator:".").first?.lowercased() == sha.lowercased()
  }
  public static func cleanHighlight(_ raw: String) throws -> String {
    let s = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in:.whitespacesAndNewlines).replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
    guard !s.isEmpty, s.utf16.count <= 2000, !s.unicodeScalars.contains(where:{ (CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t") || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value) }) else { throw AlexandriaError.invalid("Select 1–2,000 characters without control or direction overrides.") }; return s
  }
  public static func highlight(ref: SocialBookReference, book: SocialBook, text: String, comment: String = "", coverURL: String? = nil) throws -> NostrEventTemplate {
    guard try cleanHighlight(text) == text, comment.trimmingCharacters(in:.whitespacesAndNewlines).utf16.count <= 2000, ref.isbn == nil || ref.isbn == book.isbn else { throw AlexandriaError.invalid("Invalid highlight draft.") }
    if let coverURL { guard let u = URLComponents(string:coverURL), u.scheme == "https", u.host != nil, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil, ["jpg","jpeg","png"].contains(URL(string:coverURL)!.pathExtension.lowercased()) else { throw AlexandriaError.invalid("Invalid public cover URL.") } }
    func line(_ value: String, _ length: Int) -> String { String(value.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ").prefix(length)) }
    let title = line(book.title,300); let authors = book.authors.prefix(5).map { line($0,200) }.filter { !$0.isEmpty }
    var citation = "“" + title + "”"; if !authors.isEmpty { citation += " — " + authors.joined(separator:", ") }; if let isbn = book.isbn { citation += " · ISBN " + isbn }
    let own = comment.trimmingCharacters(in:.whitespacesAndNewlines)
    var full = (own.isEmpty ? "" : own + "\n\n") + citation + "\nProduced by Alexandria https://zapstore.dev/apps/com.wingmanbefree.alexandria"
    if let coverURL { full += "\n" + coverURL }
    var tags = [["i",ref.externalId],["k",ref.externalKind],["comment",full],["title",title]] + authors.map { ["author",$0] }
    if let coverURL { tags.append(["image",coverURL]) }
    tags += [["alt","Highlight from “" + line(book.title,80) + "”" + (authors.first.map { " by " + String($0.prefix(80)) } ?? "") + ", shared with Alexandria"],["client","Alexandria"]] + labels("highlight")
    return .init(kind:9802,tags:tags,content:text)
  }
  public static func deletion(ids: [String], addresses: [String] = [], kinds: [Int] = []) -> NostrEventTemplate { .init(kind:5,tags:ids.map { ["e",$0] } + addresses.map { ["a",$0] } + kinds.map { ["k",String($0)] },content:"Removed in Alexandria") }
  public static func follows(base: NostrEvent?, target: String, follow: Bool) throws -> NostrEventTemplate {
    guard SocialGiftWrap.validHex(target,bytes:32), base == nil || (base!.kind == 3 && Identity.verify(base!)) else { throw AlexandriaError.invalid("Invalid follow list.") }
    var tags = base?.tags ?? []; if follow { if !tags.contains(where:{ $0.count >= 2 && $0[0] == "p" && $0[1] == target }) { tags.append(["p",target]) } } else { tags.removeAll { $0.count >= 2 && $0[0] == "p" && $0[1] == target } }
    return .init(kind:3,tags:tags,content:base?.content ?? "",createdAt:max(Int(Date().timeIntervalSince1970),(base?.created_at ?? 0) + 1))
  }
  public static func group(id: String, name: String, members: [String], updatedAt: Int64, identity: Identity) throws -> NostrEventTemplate {
    guard members.count <= 200, members.allSatisfy({ SocialGiftWrap.validHex($0,bytes:32) }) else { throw AlexandriaError.invalid("Invalid group members.") }
    let items = [["title",String(name.prefix(100))],["alexandria-updated",String(updatedAt)]] + Array(Set(members)).sorted().map { ["p",$0] }
    return .init(kind:30000,tags:[["d","alexandria-" + id]],content:try NIP44.encrypt(Data(json(items).utf8),key:identity.conversationKey()))
  }
  public static func groupAsync(id: String, name: String, members: [String], updatedAt: Int64, identity: Identity) async throws -> NostrEventTemplate {
    guard members.count <= 200, members.allSatisfy({ SocialGiftWrap.validHex($0,bytes:32) }) else { throw AlexandriaError.invalid("Invalid group members.") }
    let items = [["title",String(name.prefix(100))],["alexandria-updated",String(updatedAt)]] + Array(Set(members)).sorted().map { ["p",$0] }
    return .init(kind:30000,tags:[["d","alexandria-" + id]],content:try await identity.encryptAsync(Data(json(items).utf8)))
  }
}
