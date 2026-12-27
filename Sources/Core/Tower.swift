import Foundation

let alexandriaApp = "npub1knsfj5pgzf677ptuhtll4kpf6lcp2jtz8prrfa5dg5fkr49gnh2sltxt79"
struct Workspace: Codable, Identifiable, Hashable {
    var id: String; var app: String; var label: String
    var service: String? = nil; var authority: String? = nil; var owner: String? = nil
}
struct RemoteBook: Identifiable {
    var id: String; var object: String; var size: Int; var title: String; var authors: [String]
    var fileID: String? = nil; var workspace: Workspace? = nil
}
final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
struct ExpiredUploadURL: LocalizedError { var errorDescription: String? { "The prepared upload URL expired. Retry explicitly to prepare a replacement object; the old checkpoint is retained in transfer history." } }
struct Tower {
    let origin: URL; let identity: Identity
    var transport: URLSession = Tower.session
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 300
        return URLSession(configuration:configuration,delegate:NoRedirect(),delegateQueue:nil)
    }()
    init(origin: String, identity: Identity) throws {
        guard let u = URL(string: origin), u.scheme == "https", let host = u.host, !host.lowercased().hasSuffix(".fips"), u.user == nil, u.password == nil, u.query == nil, u.fragment == nil, u.path == "" || u.path == "/" else { throw AlexandriaError.invalid("Enter an HTTPS Tower origin without a path") }
        self.origin = URL(string: "https://" + u.host! + (u.port.map { ":\($0)" } ?? ""))!; self.identity = identity
    }
    func boundedResponse(_ request: URLRequest, limit: Int, progress: (@Sendable (Int64,Int64?) -> Void)? = nil) async throws -> (Data,URLResponse) {
        let (stream,response) = try await transport.bytes(for:request)
        guard response.expectedContentLength <= Int64(limit) else { throw AlexandriaError.invalid("Response exceeds the download limit") }
        var result = Data(); result.reserveCapacity(min(limit,max(0,Int(response.expectedContentLength))))
        let total = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        for try await byte in stream {
            if result.count.isMultiple(of:65536) { try Task.checkCancellation(); progress?(Int64(result.count),total) }
            guard result.count < limit else { throw AlexandriaError.invalid("Response exceeds the download limit") }
            result.append(byte)
        }
        progress?(Int64(result.count),total)
        return (result,response)
    }
    func raw(_ method: String, _ path: String, body: [String: Any]? = nil, app: String? = nil, signed: Bool = true, progress: (@Sendable (Int64,Int64?) -> Void)? = nil, uploadProgress: ((Double) -> Void)? = nil) async throws -> (Data, Int) {
        let trace = Trace.active ?? Trace()
        trace.log(.request)
        var responded = false
        defer { if !responded { trace.log(.networkError) } }
        guard path.first == "/", !path.hasPrefix("//"), let url = URL(string: origin.absoluteString + path), url.host == origin.host else { throw AlexandriaError.invalid("Unsafe request path") }
        var request = URLRequest(url: url, cachePolicy:.reloadIgnoringLocalCacheData); request.httpMethod = method
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys,.withoutEscapingSlashes]); request.setValue("application/json",forHTTPHeaderField:"Content-Type") }
        if signed {
            var tags = [["u",url.absoluteString],["method",method]]
            if let bytes = request.httpBody { tags.append(["payload",SHA256Hex.of(bytes)]) }
            let event = try await identity.signAsync(kind:27235,tags:tags,content:"")
            request.setValue("Nostr " + (try JSONEncoder().encode(event)).base64EncodedString(),forHTTPHeaderField:"Authorization")
        }
        if let app { request.setValue(app,forHTTPHeaderField:"x-flightdeck-pg-app-npub") }
        let limit = (path.hasSuffix("/content") || path.hasSuffix("/object")) ? 200*1024*1024 : 32*1024*1024
        let data: Data; let response: URLResponse
        if let uploadProgress, let body = request.httpBody {
            request.httpBody = nil
            (data,response) = try await transport.upload(for:request,from:body,delegate:ShareUploadProgress(update:uploadProgress))
            guard data.count <= limit else { throw AlexandriaError.invalid("Upload response exceeds limit") }
        } else { (data,response) = try await boundedResponse(request,limit:limit,progress:progress) }
        guard let response = response as? HTTPURLResponse else { throw AlexandriaError.invalid("Invalid server response") }
        responded = true
        trace.log(.response, status: response.statusCode)
        return (data,response.statusCode)
    }
    func request(_ method: String, _ path: String, body: [String: Any]? = nil, app: String? = nil) async throws -> [String:Any] {
        let (data,status) = try await raw(method,path,body:body,app:app)
        guard (200...299).contains(status) else { throw AlexandriaError.invalid("NStack request refused (HTTP \(status)). Changes remain on this device.") }
        guard let json = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw AlexandriaError.invalid("Invalid NStack response") }; return json
    }
    @discardableResult func discover(direct: Bool) async throws -> [String] {
        let (data,status) = try await raw("GET","/.well-known/nstack.json",signed:false)
        if status == 404 && direct { return [] }
        guard status == 200, let d = try JSONSerialization.jsonObject(with:data) as? [String:Any], d["schema"] as? String == "org.wingman.nstack.services", d["schema_version"] as? Int == 1, let services = d["services"] as? [[String:Any]], let tower = services.first(where:{$0["kind"] as? String == "tower"}), let endpoint = tower["endpoint"] as? String, try Tower(origin:endpoint,identity:identity).origin == origin, (tower["protocols"] as? [String] ?? []).contains("nip-98") else { throw AlexandriaError.invalid("Tower descriptor is missing or does not match this HTTPS origin. Direct connection requires explicit consent.") }
        return Array(services.filter { $0["kind"] as? String == "nostr_relay" }.compactMap { $0["endpoint"] as? String }.filter(SocialRelay.validURL).prefix(8))
    }
    func workspaces() async throws -> [Workspace] {
        var result: [Workspace] = []; var cursor: String?; var seen = Set<String>()
        for _ in 0..<200 {
            let page = try await request("GET","/api/v4/flightdeck-pg/workspaces?limit=200" + (cursor.map{"&cursor=" + $0.addingPercentEncoding(withAllowedCharacters:.urlQueryAllowed)!} ?? ""))
            guard let rows = page["workspaces"] as? [[String:Any]], page["partial"] as? Bool != true, page["complete"] as? Bool != false else { throw AlexandriaError.invalid("Incomplete workspace list") }
            for row in rows {
                guard let i = row["identity"] as? [String:Any], let id = i["workspace_id"] as? String, UUID(uuidString:id) != nil, let app = i["app_npub"] as? String, NostrKeys.publicKeyHex(npub: app) != nil else { continue }
                result.append(Workspace(id:id,app:app,label:row["label"] as? String ?? row["name"] as? String ?? "Workspace",service:i["tower_service_npub"] as? String,authority:i["workspace_service_npub"] as? String,owner:i["workspace_owner_npub"] as? String))
            }
            guard let next = page["next_cursor"] as? String, !next.isEmpty else { return result }
            guard seen.insert(next).inserted else { throw AlexandriaError.invalid("Repeated workspace cursor") }; cursor = next
        }
        throw AlexandriaError.invalid("Too many workspace pages")
    }
    func base(_ w: Workspace) -> String { "/api/v4/flightdeck-pg/workspaces/\(w.id)" }
    func ensure(_ w: Workspace) async throws {
        let path = base(w) + "/apps/\(alexandriaApp)/registration"
        var (data,status) = try await raw("POST",path,body:["app_name":"Alexandria","capabilities":["app_rows.private_only"]],app:w.app)
        if status == 403 { (data,status) = try await raw("GET",path,app:w.app) }
        guard (200...299).contains(status), let json = try JSONSerialization.jsonObject(with:data) as? [String:Any], let r = json["registration"] as? [String:Any], r["app_npub"] as? String == alexandriaApp, r["installed"] as? Bool == true, r["enabled"] as? Bool == true else { throw AlexandriaError.invalid("Ask a workspace manager to enable Alexandria. Existing disabled registrations are respected.") }
    }
    func rows(_ w: Workspace, _ collection: String) async throws -> [[String:Any]] {
        var all: [[String:Any]] = []
        for page in 0..<200 {
            let response = try await request("GET",base(w)+"/apps/\(alexandriaApp)/db/\(collection)/rows?limit=500&offset=\(page*500)&visibility=private&owner_npub=\(identity.npub)",app:w.app)
            guard let rows = response["rows"] as? [[String:Any]] else { throw AlexandriaError.invalid("Invalid app rows") }
            let rowBytes = (try? JSONSerialization.data(withJSONObject:rows).count) ?? Int.max
            guard all.count + rows.count <= (collection == "alexandria.books" ? 20_000 : 500), rowBytes <= 32*1024*1024 else { throw AlexandriaError.invalid("App collection exceeds sync limits") }
            all += rows.filter { $0["owner_npub"] as? String == identity.npub && $0["visibility"] as? String == "private" && ($0["row_id"] as? String ?? "").hasPrefix(identity.publicKey+".") }
            if rows.count < 500 { return all }
        }
        throw AlexandriaError.invalid("Too many app rows")
    }
    func put(_ w: Workspace, _ collection: String, suffix: String, data: [String:Any]) async throws {
        let path = base(w)+"/apps/\(alexandriaApp)/db/\(collection)/rows"
        let id = identity.publicKey + "." + suffix
        guard id.allSatisfy({$0.isASCII && ($0.isLetter || $0.isNumber || "._:-".contains($0))}) else { throw AlexandriaError.invalid("Unsafe row ID") }
        let (_,status) = try await raw("PATCH",path+"/"+id,body:["data":data],app:w.app)
        if (200...299).contains(status) { return }
        guard status == 404 else { throw AlexandriaError.invalid("Private row update refused (\(status))") }
        _ = try await request("POST",path,body:["row_id":id,"visibility":"private","data":data],app:w.app)
    }
    func catalog(_ w: Workspace) async throws -> [RemoteBook] {
        try await rows(w,"alexandria.books").compactMap { row in
            guard let d = row["data"] as? [String:Any], let hash = d["sha256"] as? String, hash.count == 64, Data(hex:hash)?.count == 32, row["row_id"] as? String == identity.publicKey+"."+hash, let object = d["storage_object_id"] as? String, UUID(uuidString:object) != nil, let size = Self.storageSize(d), size > 0, size <= 200*1024*1024 else { return nil }
            return RemoteBook(id:hash,object:object,size:size,title:d["title"] as? String ?? "Untitled",authors:d["authors"] as? [String] ?? [])
        }
    }
    private static func storageSize(_ meta: [String:Any]) -> Int? {
        // Storage can serialize a database BIGINT as decimal text. Never coerce booleans or round fractions.
        let value = meta["size_bytes"]
        let size: Int?
        if let text = value as? String, text.utf8.allSatisfy({ (48...57).contains($0) }) {
            size = Int(text)
        } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            size = Int(number.stringValue)
        } else {
            size = nil
        }
        return size
    }
    static func verifyDownloadMetadata(_ meta: [String:Any], for book: RemoteBook) throws {
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions.insert(.withFractionalSeconds)
        guard let completed = meta["completed_at"] as? String,
              timestamp.date(from:completed) != nil || ISO8601DateFormatter().date(from:completed) != nil else {
            throw AlexandriaError.invalid("Storage has no valid completion time. Finish the upload, then Retry.")
        }
        let size = storageSize(meta)
        guard (1...SharedEPUB.maximumSize).contains(book.size), size == book.size else {
            throw AlexandriaError.invalid("Storage size is invalid or differs from the catalog. Refresh the catalog and check the original upload.")
        }
        guard let hash = meta["sha256_hex"] as? String, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ $0 < 128 }), hash.lowercased() == book.id else {
            throw AlexandriaError.invalid("Storage SHA-256 differs from the catalog. Verify the original EPUB before retrying.")
        }
    }
    func download(_ book: RemoteBook, progress: (@Sendable (Int64,Int64?) -> Void)? = nil) async throws -> Data {
        guard (book.fileID == nil) == (book.workspace == nil) else { throw AlexandriaError.invalid("Incomplete Drive file context; resolve the file again before downloading") }
        if let file = book.fileID, let workspace = book.workspace {
            let latest = try await driveBook(file,workspace:workspace)
            guard latest.id == book.id, latest.object == book.object, latest.size == book.size else { throw AlexandriaError.invalid("Drive file changed after it was queued; import it again explicitly") }
            let (bytes,status) = try await raw("GET",base(workspace)+"/files/"+file+"/object",app:workspace.app,progress:progress)
            guard status == 200, bytes.count == book.size, SHA256Hex.of(bytes) == book.id else { throw AlexandriaError.invalid("Drive EPUB failed integrity verification") }; return bytes
        }
        let meta = try await request("GET","/api/v4/storage/"+book.object)
        try Self.verifyDownloadMetadata(meta, for:book)
        let (bytes,status) = try await raw("GET","/api/v4/storage/"+book.object+"/content",progress:progress)
        guard status == 200 else { throw AlexandriaError.invalid("EPUB download refused (HTTP \(status)). Check access and Retry.") }
        guard bytes.count == book.size else { throw AlexandriaError.invalid("Downloaded EPUB size differs from the catalog. Retry the download.") }
        guard SHA256Hex.of(bytes) == book.id else { throw AlexandriaError.invalid("Downloaded EPUB failed SHA-256 verification. Check the original upload.") }
        return bytes
    }
    @discardableResult func upload(_ bytes: Data, hash: String, title: String, authors: [String], workspace w: Workspace, updateMetadata: Bool = false, checkpoint: (String,String)? = nil, onPrepared: (@MainActor (String,String) throws -> Void)? = nil, progress: @escaping (Double) -> Void = { _ in }) async throws -> RemoteBook {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= SharedEPUB.maximumSize, SHA256Hex.of(bytes) == hash else { throw AlexandriaError.invalid("Local EPUB bytes no longer match their checksum") }
        let path = base(w)+"/apps/\(alexandriaApp)/db/alexandria.books/rows"
        let rowID = identity.publicKey + "." + hash
        func verifyStorage(_ book: RemoteBook) async throws {
            let meta = try await request("GET","/api/v4/storage/"+book.object)
            guard meta["is_public"] as? Bool != true,
                  (meta["object_id"] as? String ?? book.object) == book.object else {
                throw AlexandriaError.invalid("Unexpected private storage object")
            }
            try Self.verifyDownloadMetadata(meta,for:book)
        }
        func register(_ object: String, editing: Bool = false) async throws -> RemoteBook {
            try Task.checkCancellation()
            let data: [String:Any] = ["v":1,"kind":"book","sha256":hash,"storage_object_id":object,
                                      "size_bytes":bytes.count,"title":title,"authors":authors,"file_name":title+".epub"]
            let (_,status) = editing
                ? try await raw("PATCH",path+"/"+rowID,body:["data":data],app:w.app)
                : try await raw("POST",path,body:["row_id":rowID,"visibility":"private","data":data],app:w.app)
            guard (200...299).contains(status) || (!editing && status == 409) else {
                throw AlexandriaError.invalid("Private catalog write refused (HTTP \(status)). Retry to check again.")
            }
            guard let saved = try await catalog(w).first(where:{$0.id == hash}),
                  saved.size == bytes.count,
                  !updateMetadata || (saved.title == title && saved.authors == authors) else {
                throw AlexandriaError.invalid("Upload not confirmed in the private catalog. Retry to check again.")
            }
            if saved.object != object { try await verifyStorage(saved) }
            return saved
        }
        // A lost reply or another device may already have registered these bytes.
        if let existing = try await catalog(w).first(where:{$0.id == hash}) {
            guard existing.size == bytes.count else { throw AlexandriaError.invalid("Private catalog size mismatch") }
            try await verifyStorage(existing)
            if updateMetadata && (existing.title != title || existing.authors != authors) {
                return try await register(existing.object, editing:true)
            }
            return existing
        }
        try Task.checkCancellation()
        let prepared: [String:Any]
        if let checkpoint { prepared = ["object_id":checkpoint.0,"upload_url":checkpoint.1,"is_public":false] }
        else { prepared = try await request("POST",base(w)+"/storage/prepare",body:["content_type":"application/epub+zip","size_bytes":bytes.count,"file_name":title+".epub","is_public":false],app:w.app) }
        guard let object = prepared["object_id"] as? String, UUID(uuidString:object) != nil, let upload = prepared["upload_url"] as? String, let url = URL(string:upload), prepared["is_public"] as? Bool != true else { throw AlexandriaError.invalid("Invalid private upload") }
        try await onPrepared?(object,upload)
        try Task.checkCancellation()
        if checkpoint != nil {
            let meta = try await request("GET","/api/v4/storage/"+object)
            if meta["completed_at"] is String {
                guard (meta["sha256_hex"] as? String)?.lowercased() == hash, Self.storageSize(meta) == bytes.count else { throw AlexandriaError.invalid("Prepared object was completed with different bytes") }
                try Task.checkCancellation()
                return try await register(object)
            }
        }
        if url == URL(string:origin.absoluteString+"/api/v4/storage/"+object) {
            guard bytes.count <= 8*1024*1024 else { throw AlexandriaError.invalid("Tower API upload limit is 8 MiB") }
            let (_,status) = try await raw("PUT","/api/v4/storage/"+object,body:["base64_data":bytes.base64EncodedString()],uploadProgress:progress)
            guard (200...299).contains(status) else { throw AlexandriaError.invalid("Private upload refused (HTTP \(status))") }
        } else {
            guard url.scheme == "https", let uploadHost = url.host, !uploadHost.lowercased().hasSuffix(".fips"), url.user == nil, url.password == nil, !url.path.hasPrefix("/api/") else { throw AlexandriaError.invalid("Unsafe object upload URL") }
            var request = URLRequest(url:url); request.httpMethod = "PUT"; request.setValue("application/epub+zip",forHTTPHeaderField:"Content-Type")
            let trace = Trace.active ?? Trace()
            trace.log(.request)
            var responded = false
            defer { if !responded { trace.log(.networkError) } }
            let (uploadBody,response) = try await transport.upload(for:request,from:bytes,delegate:ShareUploadProgress(update:progress))
            guard let r = response as? HTTPURLResponse else { throw AlexandriaError.invalid("Upload failed") }
            responded = true
            trace.log(.response, status: r.statusCode)
            if UploadExpiry.confirmed(status:r.statusCode,body:uploadBody) { throw ExpiredUploadURL() }
            guard (200...299).contains(r.statusCode) else { throw AlexandriaError.invalid("Upload failed (HTTP \(r.statusCode))") }
        }
        try Task.checkCancellation()
        _ = try await request("POST","/api/v4/storage/"+object+"/complete",body:["size_bytes":bytes.count,"sha256_hex":hash])
        try Task.checkCancellation()
        let meta = try await request("GET","/api/v4/storage/"+object)
        guard (meta["sha256_hex"] as? String)?.lowercased() == hash, Self.storageSize(meta) == bytes.count, meta["completed_at"] is String else { throw AlexandriaError.invalid("Stored upload failed integrity verification") }
        try Task.checkCancellation()
        return try await register(object)
    }
}
