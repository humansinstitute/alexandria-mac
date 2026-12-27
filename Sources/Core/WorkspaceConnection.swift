import Foundation
import P256K

/// Tower workspace v3 is public connection metadata, never an invitation or an access grant.
struct WorkspaceConnection: Equatable {
    static let prefix = "nstack:workspace:v3:"
    let service: String
    let workspaceID: String
    let authority: String
    let name: String?
    let https: String?
    let hasFIPS: Bool
    let preferred: String

    static func parse(_ input: String, now: Int = Int(Date().timeIntervalSince1970)) throws -> Self {
        guard input.utf8.count <= 8192, input.hasPrefix(prefix) else { throw invalid("Workspace connection v3 required (maximum 8 KiB)") }
        let encoded = String(input.dropFirst(prefix.count))
        guard !encoded.isEmpty, encoded.utf8.allSatisfy({(65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95}),
              let bytes = Data(base64Encoded:encoded.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/") + String(repeating:"=",count:(4-encoded.count%4)%4)),
              bytes.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"") == encoded,
              let raw = String(data:bytes,encoding:.utf8) else { throw invalid("Invalid canonical base64url connection") }
        let node = try OrderedConnectionJSON.parse(raw)
        let event = try checkedEvent(node,kind:30383,tag:"nstack-workspace-connection-v3",now:now)
        let p = try OrderedConnectionJSON.parse(event.content)
        try p.shape(["type","version","service_npub","workspace_id","workspace_service_npub","name","transports","policy"],optional:["name"])
        guard p["type"]?.string == "nstack-workspace", p["version"]?.integer == 3 else { throw invalid("Unsupported workspace version") }
        let service = try canonicalNpub(p["service_npub"]?.string,curve:true)
        guard NostrKeys.npub(publicKeyHex:event.pubkey) == service else { throw invalid("Connection signer mismatch") }
        let authority = try canonicalNpub(p["workspace_service_npub"]?.string,curve:false)
        guard let id = p["workspace_id"]?.string, id.range(of:"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",options:.regularExpression) != nil else { throw invalid("Invalid exact workspace UUID") }
        let name = p["name"]?.string
        guard p["name"] == nil || (name != nil && name!.utf16.count <= 128) else { throw invalid("Invalid workspace name") }
        guard let transports = p["transports"] else { throw invalid("Missing transports") }
        try transports.shape(["https","fips"],optional:["https","fips"])
        guard transports["https"] != nil || transports["fips"] != nil else { throw invalid("Missing transports") }
        var https: String?
        if let h = transports["https"] {
            try h.shape(["url"])
            guard let url = h["url"]?.string, canonicalHTTPSOrigin(url) == url else { throw invalid("HTTPS must be a canonical credential-free origin") }
            https = url
        }
        if let f = transports["fips"] {
            try f.shape(["peer_npub","host","port"])
            let peer = try canonicalNpub(f["peer_npub"]?.string,curve:true)
            guard f["host"]?.string == peer + ".fips", let port = f["port"]?.integer, (1...65535).contains(port) else { throw invalid("FIPS peer, host or port mismatch") }
        }
        guard let policy = p["policy"] else { throw invalid("Missing transport policy") }
        try policy.shape(["preferred","fallback"])
        guard let preferred = policy["preferred"]?.string, ["https","fips"].contains(preferred), transports[preferred] != nil, policy["fallback"]?.string == "none" else { throw invalid("Invalid explicit transport policy") }
        return Self(service:service,workspaceID:id,authority:authority,name:name,https:https,hasFIPS:transports["fips"] != nil,preferred:preferred)
    }

    func checkPins(origin: String, workspaceID: String?, service: String?, authority: String?) throws {
        guard origin == https else { return }
        guard service == nil || service == self.service else { throw Self.invalid("Stored Tower service pin mismatch") }
        if workspaceID == self.workspaceID, let authority, authority != self.authority { throw Self.invalid("Stored workspace authority pin mismatch") }
    }

    /// An explicit HTTPS choice is required even when the connection prefers unavailable FIPS.
    func verifyHTTPS(using api: Tower, now: Int = Int(Date().timeIntervalSince1970)) async throws -> VerifiedWorkspaceConnection {
        guard let https, api.origin.absoluteString == https else { throw Self.invalid("Select an advertised HTTPS endpoint. FIPS transport is unavailable on iOS.") }
        let nonce = try Identity.random(32).hex
        let path = "/api/v4/flightdeck-pg/workspaces/\(workspaceID)/connection-proof?nonce=\(nonce)"
        let reply = try await api.request("GET",path)
        guard let object = reply["proof"] as? [String:Any] else { throw Self.invalid("Missing signed connection proof") }
        try verifyProof(object,nonce:nonce,url:https + path,now:now)
        var matches: [VerifiedWorkspaceConnection] = []
        var cursor: String?; var seen = Set<String>()
        var finished = false
        for _ in 0..<200 {
            let query = cursor.map { "&cursor=" + $0.addingPercentEncoding(withAllowedCharacters:CharacterSet.alphanumerics)! } ?? ""
            let page = try await api.request("GET","/api/v4/flightdeck-pg/workspaces?limit=200" + query)
            guard page["partial"] as? Bool != true, page["complete"] as? Bool != false, let rows = page["workspaces"] as? [[String:Any]] else { throw Self.invalid("Incomplete authorized workspace list") }
            for row in rows where (row["identity"] as? [String:Any])?["workspace_id"] as? String == workspaceID {
                matches.append(try membership(row))
            }
            guard let next = page["next_cursor"] as? String, !next.isEmpty else {
                guard page["has_more"] as? Bool != true else { throw Self.invalid("Missing workspace page cursor") }
                finished = true; break
            }
            guard !rows.isEmpty, seen.insert(next).inserted else { throw Self.invalid("Invalid workspace pagination") }; cursor = next
        }
        guard finished, matches.count == 1, let authorized = matches.first else { throw Self.invalid("This identity cannot access the exact workspace. Ask its owner to invite your own identity.") }
        var membershipReply = try await api.request("GET","/api/v4/flightdeck-pg/workspaces/\(workspaceID)/me",app:authorized.workspace.app)
        membershipReply["label"] = authorized.workspace.label
        let current = try membership(membershipReply)
        guard current == authorized else { throw Self.invalid("Workspace membership or authority changed") }
        return current
    }

    func verifyProof(_ object: [String:Any], nonce: String, url: String, now: Int) throws {
        // Outer HTTP JSON formatting is immaterial, as on Android; signed content is canonical.
        let data = try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys,.withoutEscapingSlashes])
        guard data.count <= 8192 else { throw Self.invalid("Oversized connection proof") }
        let node = try OrderedConnectionJSON.parse(String(decoding:data,as:UTF8.self))
        let event = try Self.checkedEvent(node,kind:30384,tag:"nstack-connection-challenge-v1",now:now)
        guard NostrKeys.npub(publicKeyHex:event.pubkey) == service else { throw Self.invalid("Backend service signer mismatch") }
        let p = try OrderedConnectionJSON.parse(event.content)
        try p.shape(["nonce","service_npub","workspace_id","workspace_service_npub","request_url","expires_at"])
        guard p["nonce"]?.string == nonce, p["request_url"]?.string == url, p["service_npub"]?.string == service, p["workspace_id"]?.string == workspaceID, p["workspace_service_npub"]?.string == authority,
              let expiry = p["expires_at"]?.integer, expiry > now, expiry <= now + 60, event.created_at >= now - 60 else { throw Self.invalid("Expired or mismatched connection proof") }
    }

    private func membership(_ row: [String:Any]) throws -> VerifiedWorkspaceConnection {
        guard let i = row["identity"] as? [String:Any], i["workspace_id"] as? String == workspaceID,
              i["tower_service_npub"] as? String == service, i["workspace_service_npub"] as? String == authority else { throw Self.invalid("Exact workspace authority mismatch") }
        let owner = try Self.canonicalNpub(i["workspace_owner_npub"] as? String,curve:true)
        let app = try Self.canonicalNpub(i["app_npub"] as? String,curve:true)
        return VerifiedWorkspaceConnection(workspace:Workspace(id:workspaceID,app:app,label:row["label"] as? String ?? row["name"] as? String ?? name ?? "Workspace"),service:service,authority:authority,owner:owner)
    }
    private static func checkedEvent(_ node: OrderedConnectionJSON, kind: Int, tag: String, now: Int) throws -> NostrEvent {
        try node.shape(["kind","created_at","tags","content","pubkey","id","sig"])
        guard node["kind"]?.integer == kind, let time = node["created_at"]?.integer, time >= 0, time <= now + 300,
              node["tags"]?.raw == "[[\"d\",\(NostrSerialization.quote(tag))]]" else { throw invalid("Invalid connection event kind, time or tags") }
        let event = try JSONDecoder().decode(NostrEvent.self,from:Data(node.raw.utf8))
        guard Identity.verify(event) else { throw invalid("Invalid connection signature") }; return event
    }
    private static func canonicalNpub(_ value: String?, curve: Bool) throws -> String {
        guard let value, let decoded = Bech32.decode(value), decoded.hrp == "npub", decoded.data.count == 32, Bech32.encode(hrp:"npub",data:decoded.data) == value else { throw invalid("Invalid canonical authority identifier") }
        if curve { _ = try P256K.KeyAgreement.PublicKey(dataRepresentation:Data([2]) + decoded.data,format:.compressed) }
        return value
    }
    private static func canonicalHTTPSOrigin(_ value: String) -> String? {
        guard let c = URLComponents(string:value), c.scheme == "https", let host = c.host, host == host.lowercased(), !host.hasSuffix(".fips"), !host.isEmpty, c.user == nil, c.password == nil, c.path.isEmpty, c.query == nil, c.fragment == nil, c.port != 443, c.port == nil || (1...65535).contains(c.port!) else { return nil }
        let escapedHost = host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host
        return "https://" + escapedHost + (c.port.map { ":\($0)" } ?? "")
    }
    fileprivate static func invalid(_ message: String) -> AlexandriaError { .invalid(message) }
}
struct VerifiedWorkspaceConnection: Equatable {
    let workspace: Workspace
    let service: String
    let authority: String
    let owner: String
}

/// Kotlin JsonObject preserves insertion order. Sorting keys changes the signed contract.
/// Parse without whitespace, duplicate keys or noncanonical JSON string escapes, retaining object order.
private indirect enum OrderedConnectionJSON {
    case object([(String,OrderedConnectionJSON)])
    case array([OrderedConnectionJSON])
    case stringValue(String)
    case primitive(String)
    var string: String? { if case .stringValue(let s) = self { return s }; return nil }
    var integer: Int? { if case .primitive(let s) = self, let n = Int(s), String(n) == s { return n }; return nil }
    subscript(_ key: String) -> Self? { if case .object(let pairs) = self { return pairs.first { $0.0 == key }?.1 }; return nil }
    var raw: String {
        switch self {
        case .object(let pairs): return "{" + pairs.map { NostrSerialization.quote($0.0) + ":" + $0.1.raw }.joined(separator:",") + "}"
        case .array(let values): return "[" + values.map(\.raw).joined(separator:",") + "]"
        case .stringValue(let s): return NostrSerialization.quote(s)
        case .primitive(let s): return s
        }
    }
    func shape(_ keys: Set<String>, optional: Set<String> = []) throws {
        guard case .object(let pairs) = self else { throw WorkspaceConnection.invalid("Expected object") }
        let actual = Set(pairs.map(\.0))
        guard actual.isSubset(of:keys), keys.subtracting(optional).isSubset(of:actual) else { throw WorkspaceConnection.invalid("Unknown or missing connection fields") }
    }
    static func parse(_ raw: String) throws -> Self {
        var parser = Parser(bytes:Array(raw.utf8)); let result = try parser.value(depth:0)
        guard parser.index == parser.bytes.count, result.raw == raw else { throw WorkspaceConnection.invalid("Noncanonical or duplicate connection JSON") }
        return result
    }
    private struct Parser {
        let bytes: [UInt8]; var index = 0
        mutating func take(_ byte: UInt8) -> Bool { guard index < bytes.count, bytes[index] == byte else { return false }; index += 1; return true }
        mutating func text() throws -> String {
            let start = index
            guard take(34) else { throw WorkspaceConnection.invalid("Expected string") }
            var escaped = false
            while index < bytes.count {
                let b = bytes[index]; index += 1
                if b == 34 && !escaped {
                    return try JSONDecoder().decode(String.self,from:Data(bytes[start..<index]))
                }
                if b == 92 && !escaped { escaped = true } else { escaped = false }
            }
            throw WorkspaceConnection.invalid("Unterminated connection string")
        }
        mutating func value(depth: Int) throws -> OrderedConnectionJSON {
            guard depth < 24, index < bytes.count else { throw WorkspaceConnection.invalid("Invalid or deeply nested connection") }
            if take(123) {
                var pairs: [(String,OrderedConnectionJSON)] = []; var keys = Set<String>()
                if take(125) { return .object(pairs) }
                repeat {
                    let key = try text()
                    guard keys.insert(key).inserted, take(58) else { throw WorkspaceConnection.invalid("Duplicate key or invalid object") }
                    pairs.append((key,try value(depth:depth+1)))
                } while take(44)
                guard take(125) else { throw WorkspaceConnection.invalid("Invalid object end") }; return .object(pairs)
            }
            if take(91) {
                var values: [OrderedConnectionJSON] = []
                if take(93) { return .array(values) }
                repeat { values.append(try value(depth:depth+1)) } while take(44)
                guard take(93) else { throw WorkspaceConnection.invalid("Invalid array end") }; return .array(values)
            }
            if bytes[index] == 34 { return .stringValue(try text()) }
            let start = index
            while index < bytes.count, ![44,93,125].contains(bytes[index]) { index += 1 }
            let token = String(decoding:bytes[start..<index],as:UTF8.self)
            guard ["true","false","null"].contains(token) || token.range(of:"^-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?$",options:.regularExpression) != nil else { throw WorkspaceConnection.invalid("Invalid JSON primitive") }
            return .primitive(token)
        }
    }
}
