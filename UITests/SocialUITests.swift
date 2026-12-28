import XCTest

final class SocialUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testOwnIdentityAndExplicitEPUBAudiencesRequireRedistributionConsent() throws {
        let app = try AlexandriaUIFixture.launch(test:self)
        XCTAssertTrue(AlexandriaUIFixture.book(in:app).waitForExistence(timeout:20))
        AlexandriaUIFixture.ownIdentity(app:app)
        AlexandriaUIFixture.capture("Own identity settings and privacy guidance",app:app,test:self)
        AlexandriaUIFixture.tab("Library",app:app)
        let book = AlexandriaUIFixture.book(in:app)
        XCTAssertTrue(book.waitForExistence(timeout:15)); book.press(forDuration:1.2)
        let share = app.buttons["Share EPUB…"]
        XCTAssertTrue(share.waitForExistence(timeout:8)); share.tap()
        XCTAssertTrue(app.navigationBars["Share EPUB"].waitForExistence(timeout:8))
        let consent = app.switches["redistributionConsent"].exists ? app.switches["redistributionConsent"] : app.switches["I have the right to redistribute this EPUB"]
        let upload = app.buttons["shareEPUBAction"].exists ? app.buttons["shareEPUBAction"] : app.buttons["Upload and share EPUB"]
        XCTAssertTrue(consent.waitForExistence(timeout:8))
        XCTAssertTrue(upload.exists); XCTAssertFalse(upload.isEnabled,"No file publication before explicit redistribution consent")
        AlexandriaUIFixture.capture("Encrypted EPUB recipients and consent",app:app,test:self)
        let mode = app.buttons["epubShareMode"].exists ? app.buttons["epubShareMode"] : app.buttons.matching(NSPredicate(format:"label CONTAINS 'Private recipients'")).firstMatch
        XCTAssertTrue(mode.exists); mode.tap()
        let linkMode = app.buttons["Share a link · no relay announcement"]
        XCTAssertTrue(linkMode.waitForExistence(timeout:5)); linkMode.tap()
        XCTAssertTrue(app.staticTexts["Anyone with the URL can download the plaintext EPUB. The URL is not secret access control."].waitForExistence(timeout:5))
        let linkUpload = app.buttons["shareEPUBAction"].exists ? app.buttons["shareEPUBAction"] : app.buttons["Upload and create link"]
        XCTAssertFalse(linkUpload.isEnabled)
        AlexandriaUIFixture.reveal(consent,app:app)
        consent.tap()
        if consent.value as? String != "1" { consent.coordinate(withNormalizedOffset:CGVector(dx:0.9,dy:0.5)).tap() }
        XCTAssertEqual(consent.value as? String,"1")
        AlexandriaUIFixture.capture("Link only consent enabled",app:app,test:self)
        AlexandriaUIFixture.reveal(linkUpload,app:app)
        let enabled = XCTNSPredicateExpectation(predicate:NSPredicate(format:"enabled == true"),object:linkUpload)
        XCTAssertEqual(XCTWaiter.wait(for:[enabled],timeout:5),.completed)
        AlexandriaUIFixture.capture("Link only EPUB explicit plaintext audience",app:app,test:self)
        // Do not upload, post, or contact relays during this UI/layout test.
        app.terminate()
    }

    func testSocialSectionsAndPrivateDefaultShelfPreview() throws {
        let app = try AlexandriaUIFixture.launch(test:self)
        XCTAssertTrue(AlexandriaUIFixture.book(in:app).waitForExistence(timeout:20))
        AlexandriaUIFixture.ownIdentity(app:app)
        AlexandriaUIFixture.tab("Social",app:app)
        XCTAssertTrue(app.navigationBars["Social"].waitForExistence(timeout:8))
        let shelf = app.buttons["Create and share a shelf"]
        AlexandriaUIFixture.reveal(shelf,app:app)
        XCTAssertTrue(shelf.waitForExistence(timeout:8)); shelf.tap()
        XCTAssertTrue(app.navigationBars["Shelf"].waitForExistence(timeout:8))
        XCTAssertTrue(app.staticTexts["Only me does not publish anything."].waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["Publish publicly"].exists)
        AlexandriaUIFixture.capture("Shelf defaults to Only me",app:app,test:self)
        app.navigationBars.buttons.element(boundBy:0).tap()
        let section = app.buttons["socialSection"].exists ? app.buttons["socialSection"] : app.buttons.matching(NSPredicate(format:"label CONTAINS 'Activity'")).firstMatch
        AlexandriaUIFixture.reveal(section,app:app)
        if !section.isHittable { app.swipeDown() }
        XCTAssertTrue(section.exists); section.tap()
        app.buttons["My shares"].tap()
        XCTAssertTrue(app.staticTexts["No queued delivery on this device"].waitForExistence(timeout:5))
        AlexandriaUIFixture.capture("My shares revocation and real outbox status",app:app,test:self)
        AlexandriaUIFixture.reveal(section,app:app)
        section.tap(); app.buttons["Sharing"].tap()
        XCTAssertTrue(app.buttons["Publish my inbox relay list"].waitForExistence(timeout:5))
        AlexandriaUIFixture.capture("NIP17 inbox setup and private state guidance",app:app,test:self)
        section.tap(); app.buttons["People"].tap()
        XCTAssertTrue(app.buttons["Follow by public key"].waitForExistence(timeout:5))
        AlexandriaUIFixture.capture("Private family groups and follows",app:app,test:self)
        let reader = app.buttons.matching(identifier:"shareWithReader").firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout:8))
        AlexandriaUIFixture.reveal(reader,app:app)
        reader.tap()
        XCTAssertTrue(app.staticTexts["Connect NStack before sending."].waitForExistence(timeout:5))
        let review = app.buttons["Review 1 EPUB"]
        XCTAssertTrue(review.exists)
        XCTAssertFalse(review.isEnabled)
        AlexandriaUIFixture.capture("One reader library review",app:app,test:self)
        app.navigationBars.buttons.element(boundBy:0).tap()
        let create = app.buttons["Create a private group"]
        AlexandriaUIFixture.reveal(create,app:app)
        create.tap()
        let search = app.textFields["Add a follow by name or public key"]
        XCTAssertTrue(search.waitForExistence(timeout:5))
        search.tap()
        search.typeText("chen")
        let add = app.buttons.matching(identifier:"addGroupReader")
        XCTAssertTrue(add.firstMatch.waitForExistence(timeout:5))
        XCTAssertEqual(add.count,2)
        AlexandriaUIFixture.capture("Same name group choices",app:app,test:self)
        add.firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier:"removeGroupReader").firstMatch.waitForExistence(timeout:5))
        app.terminate()
    }
}
