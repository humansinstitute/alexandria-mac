import XCTest
@testable import Alexandria

final class ShareStorageTests: XCTestCase {
    func testAndroidGCMCiphertextThenTagMatchesNISTVector() throws {
        // AES-256-GCM all-zero NIST test: nonce is carried separately in the encrypted kind-15 rumor.
        let cipher = Data(hex:"cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919")!
        XCTAssertEqual(try SharedEPUB.decrypt(cipher,key:Data(repeating:0,count:32),nonce:Data(repeating:0,count:12)),Data(repeating:0,count:16))
        var tampered = cipher; tampered[0] ^= 1
        XCTAssertThrowsError(try SharedEPUB.decrypt(tampered,key:Data(repeating:0,count:32),nonce:Data(repeating:0,count:12)))
        XCTAssertThrowsError(try SharedEPUB.decrypt(cipher,key:Data(repeating:1,count:32),nonce:Data(repeating:0,count:12)))
    }
    func testFreshKeysAndNoncesAndAppendedAuthenticationTag() throws {
        let plain = Data("Permitted test EPUB bytes".utf8)
        let a = try SharedEPUB.encrypt(plain), b = try SharedEPUB.encrypt(plain)
        XCTAssertEqual(a.bytes.count,plain.count+16)
        XCTAssertEqual(a.key.count,32); XCTAssertEqual(a.nonce.count,12)
        XCTAssertNotEqual(a.key,b.key); XCTAssertNotEqual(a.nonce,b.nonce)
        XCTAssertEqual(try SharedEPUB.decrypt(a.bytes,key:a.key,nonce:a.nonce),plain)
        XCTAssertThrowsError(try SharedEPUB.decrypt(a.bytes,key:a.key,nonce:b.nonce))
        XCTAssertThrowsError(try SharedEPUB.encrypt(Data()))
    }
    func testBlossomURLIsHTTPSHashPinnedWithoutAmbientAuthority() throws {
        let hash = String(repeating:"a",count:64)
        XCTAssertEqual(try SharedEPUB.blobURL("https://blobs.example/"+hash+".epub",hash:hash).host,"blobs.example")
        for value in ["http://blobs.example/"+hash,"https://blobs.fips/"+hash,"https://user:password@blobs.example/"+hash,"https://blobs.example/"+hash+"?token=x","https://blobs.example/"+hash+"#fragment","https://blobs.example/"+String(repeating:"b",count:64)] {
            XCTAssertThrowsError(try SharedEPUB.blobURL(value,hash:hash),value)
        }
    }
}
