import Foundation

/// Copies recoverable state before any explicit reset. Originals remain untouched on archive failure.
enum RecoveryArchive {
    static func preserve(_ files: [URL], under root: URL) throws -> [URL] {
        let destination = root.appendingPathComponent(UUID().uuidString.lowercased(),isDirectory:true)
        try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:true)
        var saved: [URL] = []
        for file in files where FileManager.default.fileExists(atPath:file.path) {
            let copy = destination.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.copyItem(at:file,to:copy)
            try FileManager.default.setAttributes([.protectionKey:FileProtectionType.complete],ofItemAtPath:copy.path)
            guard try SHA256Hex.ofFile(file) == SHA256Hex.ofFile(copy) else { throw AlexandriaError.invalid("Recovery archive verification failed; saved state was not reset") }
            saved.append(copy)
        }
        return saved
    }
}
