import XCTest
@testable import Alexandria
final class InteroperabilityTests: XCTestCase {
    func testPublishedNIP44Vector() throws {
        let url = try XCTUnwrap(Bundle(for:Self.self).url(forResource:"nip44-vector",withExtension:"json"))
        let v = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:String])
        let key = try XCTUnwrap(Data(hex:try XCTUnwrap(v["conversation_key"])))
        let first = try Identity(try XCTUnwrap(v["sec1"]))
        let second = try Identity(try XCTUnwrap(v["sec2"]))
        XCTAssertEqual(try first.conversationKey(peerPublicKey:second.publicKey),key)
        let nonce = try XCTUnwrap(Data(hex:try XCTUnwrap(v["nonce"])))
        let plain = Data(try XCTUnwrap(v["plaintext"]).utf8)
        XCTAssertEqual(try NIP44.encrypt(plain,key:key,nonce:nonce),v["payload"])
        XCTAssertEqual(try NIP44.decrypt(try XCTUnwrap(v["payload"]),key:key),plain)
    }
    func testAndroidMissingOptionalFieldsAndLegacyHighlights() throws {
        let json = #"{"schema":"org.wingman.alexandria.state","version":1,"books":{"a":{"bookmarks":{"b":{"id":"b","locator":"{}","label":"chapter","createdAt":1,"deleted":false,"stamp":{"wall":1,"counter":0,"device":"android"}}},"notes":{"n":{"id":"n","locator":"{}","text":"note","label":"","createdAt":2,"deleted":false,"stamp":{"wall":2,"counter":0,"device":"android"}}}}}}"#
        let state = try JSONDecoder().decode(ReadingState.self,from:Data(json.utf8))
        XCTAssertNil(state.books["a"]?.position); XCTAssertEqual(state.books["a"]?.highlights.count,0)
        XCTAssertNil(state.books["a"]?.bookmarks["b"]?.text); XCTAssertEqual(state.books["a"]?.notes["n"]?.text,"note")
        let p = Position(locator:"X",progression:0.1,stamp:Stamp(wall:10,counter:0,device:"d1"))
        XCTAssertEqual(androidCanonical(p),#"{"locator":"X","progression":0.1,"stamp":{"wall":10,"counter":0,"device":"d1"}}"#)
    }
}
