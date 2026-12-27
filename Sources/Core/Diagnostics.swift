import Foundation

struct Trace: Sendable {
    enum Event: String, Codable {
        case drop, tap, unavailable, presenting, presented, selected, cancelled, empty, stale, busy
        case opening, scoped, unscoped, readable, unreadable, parsing, parsed, duplicate, saving, saved
        case readFailed, parseFailed, saveFailed, permissionDenied, interrupted
        case transfer, retry, complete, failed, request, response, networkError, offline, timeout, expired
    }
    @TaskLocal static var active: Trace?
    let id: UUID
    init(id: UUID = UUID()) { self.id = id }
    func log(_ event: Event, status: Int? = nil) {
        #if targetEnvironment(macCatalyst)
        DiagnosticLog.shared.append(self, event, status)
        #endif
    }
    func failure(_ error: Error, fallback: Event) {
        switch error {
        case CocoaError.fileReadNoPermission, CocoaError.fileWriteNoPermission: log(.permissionDenied)
        case URLError.notConnectedToInternet: log(.offline)
        case URLError.timedOut: log(.timeout)
        case is CancellationError: log(.interrupted)
        default: log(fallback)
        }
    }
}

final class DiagnosticLog: @unchecked Sendable {
    static let shared = DiagnosticLog(directory: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Alexandria"))
    private struct Row: Codable {
        let time: Date
        let attempt: UUID
        let version: [UInt16]
        let build: UInt32
        let event: Trace.Event
        let status: Int?
    }
    private let lock = NSLock()
    private let limit: Int
    let directory: URL
    private var current: URL { directory.appendingPathComponent("events.jsonl") }
    private var previous: URL { directory.appendingPathComponent("previous.jsonl") }
    private let files = FileManager.default
    private var writeFailed = false

    init(directory: URL, limit: Int = 65536) {
        self.directory = directory
        self.limit = limit
    }

    private func encode(_ row: Row) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(row) + Data([10])
    }

    private func read(_ url: URL) throws -> Data {
        guard files.fileExists(atPath: url.path) else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: limit) ?? Data()
    }

    func append(_ trace: Trace, _ event: Trace.Event, _ status: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        do {
            let info = Bundle.main.infoDictionary
            let version = (info?["CFBundleShortVersionString"] as? String ?? "").split(separator: ".").prefix(3).compactMap { UInt16($0) }
            let build = UInt32(info?["CFBundleVersion"] as? String ?? "") ?? 0
            let line = try encode(Row(time: Date(), attempt: trace.id, version: version, build: build,
                                      event: event, status: status.flatMap { (100...599).contains($0) ? $0 : nil }))
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            var data = try read(current)
            if data.count + line.count > limit {
                try data.write(to: previous, options: .atomic)
                data = Data()
            }
            try (data + line).write(to: current, options: .atomic)
        } catch { writeFailed = true }
    }

    // Only canonical rows can leave the store, even after local edits.
    func report() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var output = Data()
        for url in [previous, current] {
            for line in try read(url).split(separator: 10) {
                guard let row = try? decoder.decode(Row.self, from: line), row.version.count <= 3,
                      row.status.map({ (100...599).contains($0) }) ?? true,
                      let canonical = try? encode(row), canonical.dropLast().elementsEqual(line) else { continue }
                output.append(canonical)
            }
        }
        return String(decoding: output, as: UTF8.self) + (writeFailed ? "Some events could not be written." : "")
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        for url in [previous, current] where files.fileExists(atPath: url.path) {
            try files.removeItem(at: url)
        }
        writeFailed = false
    }
}
