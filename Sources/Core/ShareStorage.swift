import Foundation
import CryptoKit

/// A separate publication, never the user's original private-library storage object.
struct ShareCopy: Codable, Identifiable {
    var id = UUID().uuidString.lowercased()
    var mode: String
    var bookHash: String
    var title: String
    var objectID: String?
    var url: String?
    var status = "Preparing"
    var revoked = false
    var publicationKey: String? = nil
    var uploadURL: String? = nil
    var createdAt = Int64(Date().timeIntervalSince1970 * 1000)
}

struct SharedEPUB {
    let url: URL
    let plaintextHash: String
    let size: Int
    let ciphertextHash: String?
    let key: Data?
    let nonce: Data?
    static let maximumSize = 200 * 1024 * 1024

    static func blobURL(_ value: String, hash: String) throws -> URL {
        guard hash.count == 64, Data(hex: hash)?.count == 32,
              let url = URL(string: value), url.scheme == "https", url.host != nil, !(url.host?.lowercased().hasSuffix(".fips") ?? true),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.lastPathComponent.split(separator: ".").first?.lowercased() == hash.lowercased()
        else { throw AlexandriaError.invalid("Unsafe or unpinned shared file address") }
        return url
    }

    /// CryptoKit's combined format prepends the nonce; NIP-17 uses ciphertext followed by its 16-byte tag only.
    static func encrypt(_ bytes: Data) throws -> (bytes: Data, key: Data, nonce: Data) {
        guard !bytes.isEmpty, bytes.count <= maximumSize else { throw AlexandriaError.invalid("EPUB exceeds 200 MiB") }
        let key = try Identity.random(32), nonce = try Identity.random(12)
        let sealed = try AES.GCM.seal(bytes, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce))
        return (sealed.ciphertext + sealed.tag, key, nonce)
    }

    static func decrypt(_ bytes: Data, key: Data, nonce: Data) throws -> Data {
        guard key.count == 32, nonce.count == 12, bytes.count >= 16, bytes.count <= maximumSize+16 else { throw AlexandriaError.invalid("Invalid shared file key or size") }
        let box = try AES.GCM.SealedBox(nonce:AES.GCM.Nonce(data:nonce),ciphertext:bytes.dropLast(16),tag:bytes.suffix(16))
        return try AES.GCM.open(box,using:SymmetricKey(data:key))
    }

    func download(session: URLSession = Tower.session, progress: @escaping (Double) -> Void = { _ in }) async throws -> Data {
        guard (1...Self.maximumSize).contains(size), plaintextHash.count == 64 else { throw AlexandriaError.invalid("Invalid shared file size or hash") }
        let expected = ciphertextHash ?? plaintextHash
        _ = try Self.blobURL(url.absoluteString, hash: expected)
        var request = URLRequest(url: url); request.timeoutInterval = 60
        let (stream, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw AlexandriaError.invalid("Shared file unavailable or revoked") }
        let maximum = size + (key == nil ? 0 : 16)
        guard response.expectedContentLength <= maximum else { throw AlexandriaError.invalid("Shared download is larger than announced") }
        var bytes = Data(); bytes.reserveCapacity(maximum)
        for try await byte in stream {
            try Task.checkCancellation()
            guard bytes.count < maximum else { throw AlexandriaError.invalid("Shared download exceeds announced size") }
            bytes.append(byte)
            if bytes.count % 65536 == 0 { progress(Double(bytes.count) / Double(maximum)) }
        }
        guard bytes.count == maximum, SHA256Hex.of(bytes) == expected else { throw AlexandriaError.invalid("Shared file failed SHA-256 verification") }
        let clear: Data
        if let key, let nonce, ciphertextHash != nil {
            guard key.count == 32, nonce.count == 12, bytes.count >= 16 else { throw AlexandriaError.invalid("Invalid shared file key") }
            clear = try Self.decrypt(bytes,key:key,nonce:nonce)
        } else {
            guard key == nil, nonce == nil, ciphertextHash == nil else { throw AlexandriaError.invalid("Incomplete encrypted file metadata") }
            clear = bytes
        }
        guard clear.count == size, SHA256Hex.of(clear) == plaintextHash,
              clear.starts(with: [0x50, 0x4b]) else { throw AlexandriaError.invalid("Shared EPUB failed integrity verification") }
        progress(1); return clear
    }
}

final class ShareUploadProgress: NSObject, URLSessionTaskDelegate {
    let update: (Double) -> Void
    init(update: @escaping (Double) -> Void) { self.update = update }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 { update(min(1,Double(totalBytesSent)/Double(totalBytesExpectedToSend))) }
    }
}

extension Tower {
    func sharePath(_ workspace: Workspace) -> String { base(workspace) + "/apps/\(alexandriaApp)/storage" }

    /// Persists the object identifier before uploading any byte, so interruption leaves a revocable record.
    func publishCopy(_ bytes: Data, contentType: String, fileName: String, copy: ShareCopy,
                     workspace: Workspace, preparedUpload: String? = nil, onPrepared: ((String,String) throws -> Void)? = nil, progress: @escaping (Double) -> Void = { _ in }, onObject: (String) throws -> Void) async throws -> (String, String) {
        guard !bytes.isEmpty, bytes.count <= SharedEPUB.maximumSize + 16 else { throw AlexandriaError.invalid("Shared file exceeds size limit") }
        let hash = SHA256Hex.of(bytes)
        let object: String, url: URL
        if let existing = copy.objectID, UUID(uuidString:existing) != nil, let preparedUpload, let parsed = URL(string:preparedUpload) {
            object = existing; url = parsed
        } else {
            let (data, status) = try await raw("POST", sharePath(workspace) + "/prepare", body: ["content_type":contentType,"size_bytes":bytes.count,"file_name":fileName,"is_public":false], app:workspace.app)
            guard status != 404, status != 405 else { throw AlexandriaError.invalid("This NStack does not support app-bound file sharing. No public fallback was used.") }
            guard (200...299).contains(status), let prepared = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  let id = prepared["object_id"] as? String, UUID(uuidString:id) != nil,
                  let upload = prepared["upload_url"] as? String, let parsed = URL(string:upload),
                  prepared["is_public"] as? Bool != true else { throw AlexandriaError.invalid("Invalid app-bound share upload") }
            object = id; url = parsed
        }
        try onPrepared?(object,url.absoluteString)
        try onObject(object)
        // This private, signer-owned row contains no title, ISBN, recipients or decryption material.
        try await put(workspace,"alexandria.shares",suffix:copy.id,data:["v":1,"storage_object_id":object,"sha256":hash,"size_bytes":bytes.count,"mode":copy.mode])
        let existing = try? await request("GET","/api/v4/storage/"+object)
        let completed = existing?["sha256_hex"] as? String == hash && existing?["size_bytes"] as? Int == bytes.count && existing?["completed_at"] is String
        if completed {
            // A relaunch resumes at hash-pinned publication without re-uploading already verified bytes.
        } else if url == URL(string:origin.absoluteString + "/api/v4/storage/" + object) {
            guard bytes.count <= 8*1024*1024 else { throw AlexandriaError.invalid("This Tower's direct upload limit is 8 MiB") }
            let (_,uploadStatus) = try await raw("PUT","/api/v4/storage/" + object,body:["base64_data":bytes.base64EncodedString()],uploadProgress:progress)
            guard (200...299).contains(uploadStatus) else { throw AlexandriaError.invalid("Share upload refused (HTTP \(uploadStatus))") }
        } else {
            guard url.scheme == "https", url.host != nil, !(url.host?.lowercased().hasSuffix(".fips") ?? true), url.user == nil, url.password == nil, !url.path.hasPrefix("/api/") else { throw AlexandriaError.invalid("Unsafe object upload address") }
            var request = URLRequest(url:url); request.httpMethod = "PUT"; request.httpBody = bytes
            request.setValue(contentType,forHTTPHeaderField:"Content-Type")
            let (_,response) = try await transport.upload(for:request,from:bytes,delegate:ShareUploadProgress(update:progress))
            guard let response = response as? HTTPURLResponse else { throw AlexandriaError.invalid("Invalid share upload response") }
            if response.statusCode == 401 || response.statusCode == 403 { throw AlexandriaError.invalid("Saved upload authorization expired or was refused. Revoke this attempt, then explicitly start a new one.") }
            guard (200...299).contains(response.statusCode) else { throw AlexandriaError.invalid("Share upload failed (HTTP \(response.statusCode))") }
        }
        try Task.checkCancellation()
        if !completed { _ = try await request("POST","/api/v4/storage/" + object + "/complete",body:["size_bytes":bytes.count,"sha256_hex":hash]) }
        let stored = try await request("GET","/api/v4/storage/" + object)
        guard stored["sha256_hex"] as? String == hash, stored["size_bytes"] as? Int == bytes.count, stored["completed_at"] is String else { throw AlexandriaError.invalid("Share upload readback did not match") }
        let publication = try await request("PUT",sharePath(workspace) + "/" + object + "/blossom",body:["public":true,"expected_sha256":hash],app:workspace.app)
        guard publication["storage_object_id"] as? String == object, publication["sha256_hex"] as? String == hash,
              publication["public"] as? Bool == true, let link = publication["blossom_url"] as? String else { throw AlexandriaError.invalid("NStack did not publish the expected bytes") }
        return (object, try SharedEPUB.blobURL(link,hash:hash).absoluteString)
    }

    func revokeCopy(_ object: String, workspace: Workspace) async throws {
        guard UUID(uuidString:object) != nil else { throw AlexandriaError.invalid("Invalid share object") }
        let (_,status) = try await raw("DELETE",sharePath(workspace) + "/" + object + "/blossom",app:workspace.app)
        guard (200...299).contains(status) || status == 404 else { throw AlexandriaError.invalid("Revocation pending (HTTP \(status)); retry when connected") }
    }
}
