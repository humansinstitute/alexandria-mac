import Foundation
import zlib

func gzip(_ data: Data, decompress: Bool = false) throws -> Data {
    var stream = z_stream()
    let status = decompress ? inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) : deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard status == Z_OK else { throw AlexandriaError.invalid("Compression unavailable") }
    defer { if decompress { inflateEnd(&stream) } else { deflateEnd(&stream) } }
    return try data.withUnsafeBytes { source in
        stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
        stream.avail_in = uInt(data.count)
        var output = Data(); var result: Int32 = Z_OK
        repeat {
            var buffer = [UInt8](repeating: 0, count: 16384)
            result = buffer.withUnsafeMutableBytes { target in
                stream.next_out = target.bindMemory(to: Bytef.self).baseAddress; stream.avail_out = 16384
                return decompress ? inflate(&stream, Z_NO_FLUSH) : deflate(&stream, Z_FINISH)
            }
            guard result == Z_OK || result == Z_STREAM_END else { throw AlexandriaError.invalid("Invalid compressed state") }
            output.append(contentsOf: buffer.prefix(16384 - Int(stream.avail_out)))
            guard output.count <= 32*1024*1024 else { throw AlexandriaError.invalid("State exceeds size limit") }
        } while result != Z_STREAM_END
        return output
    }
}
enum Envelope {
    struct Content: Codable { var v = 1; var compression = "gzip"; var chunks: [String] }
    static func seal(_ state: ReadingState, identity: Identity) throws -> NostrEvent {
        let packed = try gzip(JSONEncoder().encode(state)).base64EncodedString()
        var chunks: [String] = []; let chars = Array(packed.utf8)
        let key = try identity.conversationKey()
        for start in stride(from: 0, to: chars.count, by: 60000) {
            chunks.append(try NIP44.encrypt(Data(chars[start..<min(start+60000,chars.count)]), key: key))
        }
        guard chunks.count <= 64 else { throw AlexandriaError.invalid("State too large") }
        return try identity.sign(kind: 30078, tags: [["d","org.wingman.alexandria.state.v1"],["encrypted","nip44"]], content: canonical(Content(chunks: chunks)))
    }
    static func open(_ event: NostrEvent, identity: Identity) throws -> ReadingState {
        guard event.pubkey == identity.publicKey, event.kind == 30078, event.tags.contains(["encrypted","nip44"]), event.tags.contains(["d","org.wingman.alexandria.state.v1"]), Identity.verify(event) else { throw AlexandriaError.invalid("Untrusted reading state") }
        let content = try JSONDecoder().decode(Content.self, from: Data(event.content.utf8))
        guard content.v == 1, content.compression == "gzip", (1...64).contains(content.chunks.count) else { throw AlexandriaError.invalid("Unsupported state") }
        var clear = Data(); let key = try identity.conversationKey()
        for chunk in content.chunks { clear += try NIP44.decrypt(chunk, key: key) }
        guard let packed = Data(base64Encoded: clear) else { throw AlexandriaError.invalid("Invalid state encoding") }
        let state = try JSONDecoder().decode(ReadingState.self, from: gzip(packed, decompress: true))
        guard state.version == 1, state.schema == "org.wingman.alexandria.state" else { throw AlexandriaError.invalid("Unsupported state schema") }
        return state
    }
    static func sealAsync(_ state: ReadingState, identity: Identity) async throws -> NostrEvent {
        let packed = try gzip(JSONEncoder().encode(state)).base64EncodedString()
        let chars = Array(packed.utf8); var chunks: [String] = []
        for start in stride(from:0,to:chars.count,by:60000) { chunks.append(try await identity.encryptAsync(Data(chars[start..<min(start+60000,chars.count)]))) }
        guard chunks.count <= 64 else { throw AlexandriaError.invalid("State too large") }
        return try await identity.signAsync(kind:30078,tags:[["d","org.wingman.alexandria.state.v1"],["encrypted","nip44"]],content:canonical(Content(chunks:chunks)))
    }
    static func openAsync(_ event: NostrEvent, identity: Identity) async throws -> ReadingState {
        guard event.pubkey == identity.publicKey, event.kind == 30078, event.tags.contains(["encrypted","nip44"]), event.tags.contains(["d","org.wingman.alexandria.state.v1"]), Identity.verify(event) else { throw AlexandriaError.invalid("Untrusted reading state") }
        let content = try JSONDecoder().decode(Content.self,from:Data(event.content.utf8))
        guard content.v == 1,content.compression == "gzip",(1...64).contains(content.chunks.count) else { throw AlexandriaError.invalid("Unsupported state") }
        var clear = Data()
        for chunk in content.chunks { clear += try await identity.decryptAsync(chunk) }
        guard let packed = Data(base64Encoded:clear) else { throw AlexandriaError.invalid("Invalid state encoding") }
        let state = try JSONDecoder().decode(ReadingState.self,from:gzip(packed,decompress:true))
        guard state.schema == "org.wingman.alexandria.state", state.version == 1 else { throw AlexandriaError.invalid("Unsupported state schema") }; return state
    }

}
