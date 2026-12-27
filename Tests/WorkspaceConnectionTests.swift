import XCTest
@testable import Alexandria

final class WorkspaceConnectionTests: XCTestCase {
    let now = 1_800_000_000
    let workspaceID = "11111111-1111-4111-8111-111111111111"
    func signer() throws -> Identity { try Identity(String(repeating:"0",count:63) + "3") }
    func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for:Self.self).url(forResource:name,withExtension:"txt"))
        return try String(contentsOf:url,encoding:.utf8).trimmingCharacters(in:.newlines)
    }
    func encode(_ raw: String) -> String {
        WorkspaceConnection.prefix + Data(raw.utf8).base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }
    func envelope(_ content: String, key: Identity? = nil, kind: Int = 30383, time: Int? = nil) throws -> String {
        let e = try (key ?? signer()).sign(kind:kind,tags:[["d",kind == 30383 ? "nstack-workspace-connection-v3" : "nstack-connection-challenge-v1"]],content:content,time:time ?? now)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        return encode(try String(decoding:encoder.encode(e),as:UTF8.self))
    }
    func payload(origin: String = "https://tower.example", authority: String? = nil) throws -> String {
        let npub = try signer().npub
        return "{\"type\":\"nstack-workspace\",\"version\":3,\"service_npub\":\"\(npub)\",\"workspace_id\":\"\(workspaceID)\",\"workspace_service_npub\":\"\(authority ?? npub)\",\"transports\":{\"https\":{\"url\":\"\(origin)\"}},\"policy\":{\"preferred\":\"https\",\"fallback\":\"none\"}}"
    }
    func testActualTowerNostrToolsFixtureAndOpaqueNoncurveAuthority() throws {
        let c = try WorkspaceConnection.parse(fixture("workspace-connection-v3"),now:now)
        XCTAssertEqual(c.name,"Tower 📚 café\nreader"); XCTAssertEqual(c.preferred,"fips")
        XCTAssertEqual(c.https,"https://tower.example"); XCTAssertTrue(c.hasFIPS)
        let authority = Bech32.encode(hrp:"npub",data:Data(repeating:255,count:32))
        let peer = try signer().npub
        let raw = try payload(authority:authority)
            .replacingOccurrences(of:#""https":{"url":"https://tower.example"}"#,
                with:#""fips":{"peer_npub":"\#(peer)","host":"\#(peer).fips","port":43110}"#)
            .replacingOccurrences(of:#""preferred":"https""#,with:#""preferred":"fips""#)
        let opaque = try WorkspaceConnection.parse(envelope(raw),now:now)
        XCTAssertEqual(opaque.authority,authority)
        XCTAssertNil(opaque.https)
        XCTAssertEqual(opaque.workspaceID,workspaceID)
    }
    func testCanonicalJSONPreservesOrderAndRejectsDuplicateFieldsWhitespaceAndUnsupportedFields() throws {
        let payload = try payload()
        let valid = try envelope(payload)
        XCTAssertEqual(try WorkspaceConnection.parse(valid,now:now).workspaceID,workspaceID)
        let cases = [valid + "=", valid.replacingOccurrences(of:":v3:",with:":v2:"), String(repeating:"x",count:8193),
                     encode(" {}"), encode("{\"a\":1,\"a\":1}"), try envelope(" " + payload),
                     try envelope(payload.replacingOccurrences(of:"\"version\":3",with:"\"version\":3,\"version\":3")),
                     try envelope(payload.replacingOccurrences(of:"\"version\":3",with:"\"version\":4")),
                     try envelope(payload.replacingOccurrences(of:"\"version\":3",with:"\"version\":3,\"unknown\":true")),
                     try envelope(payload.replacingOccurrences(of:"\"version\":3",with:"\"version\":3.0")),
                     try envelope(payload.replacingOccurrences(of:"\"fallback\":\"none\"",with:"\"fallback\":\"https\""))]
        for raw in cases { XCTAssertThrowsError(try WorkspaceConnection.parse(raw,now:now)) }
    }
    func testRejectsUnsafeOriginsAndSignerMismatchFutureAndInvalidSignature() throws {
        for origin in ["http://tower.example","https://tower.example/","https://tower.example/path","https://user:pass@tower.example","https://tower.example?x=1","https://tower.example:443","https://TOWER.example","https://foo.fips"] {
            XCTAssertThrowsError(try WorkspaceConnection.parse(envelope(payload(origin:origin)),now:now))
        }
        let other = try Identity(String(repeating:"0",count:63) + "4")
        XCTAssertThrowsError(try WorkspaceConnection.parse(envelope(payload(),key:other),now:now))
        XCTAssertThrowsError(try WorkspaceConnection.parse(envelope(payload(),time:now+301),now:now))
        let event = try signer().sign(kind:30383,tags:[["d","nstack-workspace-connection-v3"]],content:payload(),time:now)
        let bad = NostrEvent(id:event.id,pubkey:event.pubkey,created_at:now,kind:event.kind,tags:event.tags,content:event.content,sig:String(repeating:"0",count:128))
        XCTAssertThrowsError(try WorkspaceConnection.parse(encode(String(decoding:JSONEncoder().encode(bad),as:UTF8.self)),now:now))
    }
    func testPinsCannotBeReplacedAndOpaqueAuthorityMustBeCanonical() throws {
        let c = try WorkspaceConnection.parse(envelope(payload()),now:now)
        try c.checkPins(origin:c.https!,workspaceID:c.workspaceID,service:c.service,authority:c.authority)
        XCTAssertThrowsError(try c.checkPins(origin:c.https!,workspaceID:c.workspaceID,service:"different",authority:c.authority))
        XCTAssertThrowsError(try c.checkPins(origin:c.https!,workspaceID:c.workspaceID,service:c.service,authority:"different"))
        try c.checkPins(origin:"https://other.example",workspaceID:c.workspaceID,service:"different",authority:"different")
        let npub = try signer().npub
        for bad in [npub.uppercased()," " + npub,Bech32.encode(hrp:"npub",data:Data(repeating:1,count:31)),Bech32.encode(hrp:"nsec",data:Data(repeating:1,count:32))] {
            XCTAssertThrowsError(try WorkspaceConnection.parse(envelope(payload(authority:bad)),now:now))
        }
    }
    func testFreshProofBindsServiceNonceExactURLWorkspaceAuthorityAndExpiry() throws {
        let c = try WorkspaceConnection.parse(envelope(payload()),now:now)
        let nonce = String(repeating:"a",count:64), url = "https://tower.example/proof?nonce=a"
        func proof(_ replacements: [String:String] = [:], signer key: Identity? = nil, time: Int? = nil) throws -> [String:Any] {
            let values = ["nonce":NostrSerialization.quote(nonce),"service_npub":NostrSerialization.quote(c.service),"workspace_id":NostrSerialization.quote(c.workspaceID),"workspace_service_npub":NostrSerialization.quote(c.authority),"request_url":NostrSerialization.quote(url),"expires_at":String(now+60)].merging(replacements,uniquingKeysWith:{$1})
            let content = "{" + ["nonce","service_npub","workspace_id","workspace_service_npub","request_url","expires_at"].map { NostrSerialization.quote($0) + ":" + values[$0]! }.joined(separator:",") + "}"
            return try (key ?? signer()).sign(kind:30384,tags:[["d","nstack-connection-challenge-v1"]],content:content,time:time ?? now).jsonObject
        }
        try c.verifyProof(proof(),nonce:nonce,url:url,now:now)
        try c.verifyProof(proof(time:now+1),nonce:nonce,url:url,now:now)
        let changes = [("nonce","\"wrong\""),("request_url","\"https://other.example\""),("workspace_id","\"wrong\""),("service_npub","\"wrong\""),("workspace_service_npub","\"wrong\""),("expires_at",String(now)),("expires_at",String(now+61)),("expires_at",NostrSerialization.quote(String(now+60)))]
        for (key,value) in changes { XCTAssertThrowsError(try c.verifyProof(proof([key:value]),nonce:nonce,url:url,now:now)) }
        XCTAssertThrowsError(try c.verifyProof(proof(time:now-61),nonce:nonce,url:url,now:now))
        let other = try Identity(String(repeating:"0",count:63)+"4")
        XCTAssertThrowsError(try c.verifyProof(proof(signer:other),nonce:nonce,url:url,now:now))
    }
    func testAuthenticatedHTTPSProofUsesFreshNonceAndExactMembershipAndStopsOnDenial() async throws {
        let service = try signer()
        let user = try Identity(String(repeating:"0",count:63) + "9")
        let connection = try WorkspaceConnection.parse(envelope(payload()),now:now)
        var api = try Tower(origin:"https://tower.example",identity:user)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ConnectionFixtureProtocol.self]
        api.transport = URLSession(configuration:config)
        defer { api.transport.invalidateAndCancel(); ConnectionFixtureProtocol.handler = nil }
        var paths: [String] = []; var nonces: [String] = []; var mode = "ok"
        ConnectionFixtureProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            paths.append(url.path)
            XCTAssertEqual(request.httpMethod,"GET")
            let header = try XCTUnwrap(request.value(forHTTPHeaderField:"Authorization"))
            let authBytes = try XCTUnwrap(Data(base64Encoded:String(header.dropFirst(6))))
            let auth = try JSONDecoder().decode(NostrEvent.self,from:authBytes)
            XCTAssertTrue(Identity.verify(auth)); XCTAssertEqual(auth.pubkey,user.publicKey)
            XCTAssertTrue(auth.tags.contains(["u",url.absoluteString])); XCTAssertTrue(auth.tags.contains(["method","GET"]))
            if url.path.hasSuffix("/connection-proof") {
                XCTAssertNil(request.value(forHTTPHeaderField:"x-flightdeck-pg-app-npub"))
                if mode == "denied" { return (403,Data("{}".utf8)) }
                let nonce = try XCTUnwrap(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name == "nonce"})?.value)
                XCTAssertEqual(nonce.count,64); nonces.append(nonce)
                let content = "{\"nonce\":\(NostrSerialization.quote(nonce)),\"service_npub\":\(NostrSerialization.quote(connection.service)),\"workspace_id\":\(NostrSerialization.quote(connection.workspaceID)),\"workspace_service_npub\":\(NostrSerialization.quote(connection.authority)),\"request_url\":\(NostrSerialization.quote(url.absoluteString)),\"expires_at\":\(self.now+60)}"
                let proof = try service.sign(kind:30384,tags:[["d","nstack-connection-challenge-v1"]],content:content,time:self.now)
                return (200,try JSONSerialization.data(withJSONObject:["proof":proof.jsonObject]))
            }
            let identity: [String:Any] = ["workspace_id":connection.workspaceID,"app_npub":user.npub,"workspace_owner_npub":user.npub,"tower_service_npub":connection.service,"workspace_service_npub":mode == "authority" || (mode == "membership" && url.path.hasSuffix("/me")) ? user.npub : connection.authority]
            let row: [String:Any] = ["identity":identity,"label":"Exact"]
            if url.path.hasSuffix("/me") {
                XCTAssertEqual(request.value(forHTTPHeaderField:"x-flightdeck-pg-app-npub"),user.npub)
                return (200,try JSONSerialization.data(withJSONObject:row))
            }
            return (200,try JSONSerialization.data(withJSONObject:["workspaces":mode == "absent" ? [] : [row]]))
        }
        let first = try await connection.verifyHTTPS(using:api,now:now)
        XCTAssertEqual(first.workspace.id,workspaceID)
        _ = try await connection.verifyHTTPS(using:api,now:now)
        XCTAssertEqual(Set(nonces).count,2)
        XCTAssertEqual(paths.count,6)
        for failure in ["denied","absent","authority","membership"] {
            mode = failure; let before = paths.count
            do { _ = try await connection.verifyHTTPS(using:api,now:now); XCTFail("Must reject \(failure)") } catch {}
            XCTAssertEqual(paths.count-before,failure == "denied" ? 1 : failure == "membership" ? 3 : 2)
        }
    }

}

private final class ConnectionFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int,Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw AlexandriaError.invalid("Missing fixture handler") }
            let (status,data) = try handler(request)
            let response = HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"application/json"])!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    override func stopLoading() {}
}
