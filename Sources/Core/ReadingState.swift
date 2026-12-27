import Foundation

struct Stamp: Codable, Comparable, Equatable {
    var wall: Int64; var counter: Int; var device: String
    static func < (a: Self, b: Self) -> Bool {
        if a.wall != b.wall { return a.wall < b.wall }
        if a.counter != b.counter { return a.counter < b.counter }
        return a.device < b.device
    }
}
struct Position: Codable, Equatable {
    var locator: String; var progression: Double?; var stamp: Stamp
    var deviceLabel: String? = nil
    var furthestReset: Stamp? = nil
}
struct Annotation: Codable, Identifiable, Equatable {
    var id: String; var locator: String; var text: String?; var label: String
    var progression: Double?; var createdAt: Int64; var deleted: Bool; var stamp: Stamp
}
struct BookState: Codable, Equatable {
    var position: Position?
    var positions: [String: Position] = [:]
    var furthest: Position?

    func offer(for device: String) -> Position? {
        guard let position, position.stamp.device != device,
              position.locator != positions[device]?.locator else { return nil }
        return position
    }

    mutating func resetFurthest(locator: String, progression: Double, stamp: Stamp) {
        furthest = Position(locator: locator, progression: progression, stamp: stamp, furthestReset: stamp)
    }

    mutating func record(_ position: Position) {
        var local = position
        local.furthestReset = furthest?.furthestReset
        mergePosition(local)
    }

    // Incoming rows retain the generation their writer actually observed.
    mutating func mergePosition(_ p: Position) {
        func newer(_ old: Position?) -> Bool {
            guard let old else { return true }
            return old.stamp == p.stamp ? androidCanonical(old) < androidCanonical(p) : old.stamp < p.stamp
        }
        if newer(positions[p.stamp.device]) { positions[p.stamp.device] = p }
        if newer(position) { position = p }
        considerPeak(p)
    }

    mutating func considerPeak(_ p: Position) {
        guard let value = p.progression else { return }
        if let peak = furthest, let progress = peak.progression {
            if p.furthestReset != peak.furthestReset {
                guard let reset = p.furthestReset, peak.furthestReset.map({ $0 < reset }) ?? true else { return }
                furthest = p
                return
            }
            if value < progress { return }
            if value == progress {
                if p.stamp < peak.stamp { return }
                if p.stamp == peak.stamp && androidCanonical(p) <= androidCanonical(peak) { return }
            }
        }
        furthest = p
    }

    var bookmarks: [String: Annotation] = [:]
    var notes: [String: Annotation] = [:]
    var highlights: [String: Annotation] = [:]
    enum CodingKeys: CodingKey { case position, positions, furthest, bookmarks, notes, highlights }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rows = try c.decodeIfPresent([String: Position].self, forKey: .positions) ?? [:]
        for p in rows.values { mergePosition(p) }
        if let legacy = try c.decodeIfPresent(Position.self, forKey: .position) { mergePosition(legacy) }
        if let peak = try c.decodeIfPresent(Position.self, forKey: .furthest) { considerPeak(peak) }
        bookmarks = try c.decodeIfPresent([String: Annotation].self, forKey: .bookmarks) ?? [:]
        notes = try c.decodeIfPresent([String: Annotation].self, forKey: .notes) ?? [:]
        highlights = try c.decodeIfPresent([String: Annotation].self, forKey: .highlights) ?? [:]
    }
}
struct ReadingState: Codable, Equatable {
    var schema = "org.wingman.alexandria.state"
    var version = 1
    var books: [String: BookState] = [:]
    mutating func merge(_ other: Self) {
        for (hash, b) in other.books {
            var a = books[hash] ?? BookState()
            if let p = a.position { a.mergePosition(p) }
            for p in b.positions.values { a.mergePosition(p) }
            if let p = b.position { a.mergePosition(p) }
            if let peak = b.furthest { a.considerPeak(peak) }
            func joined(_ lhs: [String: Annotation], _ rhs: [String: Annotation]) -> [String: Annotation] {
                lhs.merging(rhs) { x, y in
                    if x.stamp != y.stamp { return x.stamp < y.stamp ? y : x }
                    if x.deleted != y.deleted { return y.deleted ? y : x }
                    return androidCanonical(x) < androidCanonical(y) ? y : x
                }
            }
            a.bookmarks = joined(a.bookmarks,b.bookmarks); a.notes = joined(a.notes,b.notes); a.highlights = joined(a.highlights,b.highlights)
            books[hash] = a
        }
    }
    var maxStamp: Stamp? {
        var stamps: [Stamp] = []
        for book in books.values {
            if let position = book.position { stamps.append(position.stamp) }
            if let peak = book.furthest { stamps.append(peak.stamp) }
            if let reset = book.furthest?.furthestReset { stamps.append(reset) }
            stamps += book.bookmarks.values.map(\.stamp)
            stamps += book.notes.values.map(\.stamp)
            stamps += book.highlights.values.map(\.stamp)
        }
        return stamps.max()
    }
}
func canonical<T: Encodable>(_ item: T) -> String {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
    return String(data: try! e.encode(item), encoding: .utf8)!
}

// Kotlin serialization writes fields in declaration order and omits nulls.
func androidCanonical(_ p: Position) -> String {
    var fields = ["\"locator\":" + NostrSerialization.quote(p.locator)]
    if let n = p.progression { fields.append("\"progression\":" + String(n)) }
    fields.append("\"stamp\":" + androidStamp(p.stamp))
    if let label = p.deviceLabel { fields.append("\"deviceLabel\":" + NostrSerialization.quote(label)) }
    if let reset = p.furthestReset { fields.append("\"furthestReset\":" + androidStamp(reset)) }
    return "{" + fields.joined(separator:",") + "}"
}
func androidStamp(_ s: Stamp) -> String {
    "{\"wall\":\(s.wall),\"counter\":\(s.counter),\"device\":" + NostrSerialization.quote(s.device) + "}"
}
func androidCanonical(_ a: Annotation) -> String {
    var fields = ["\"id\":" + NostrSerialization.quote(a.id), "\"locator\":" + NostrSerialization.quote(a.locator)]
    if let text = a.text { fields.append("\"text\":" + NostrSerialization.quote(text)) }
    fields.append("\"label\":" + NostrSerialization.quote(a.label))
    if let n = a.progression { fields.append("\"progression\":" + String(n)) }
    fields += ["\"createdAt\":\(a.createdAt)", "\"deleted\":\(a.deleted)", "\"stamp\":" + androidStamp(a.stamp)]
    return "{" + fields.joined(separator:",") + "}"
}
