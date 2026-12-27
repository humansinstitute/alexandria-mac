import XCTest

enum AlexandriaUIFixture {
    static func launch(test: XCTestCase) throws -> XCUIApplication {
        let fixture = try XCTUnwrap(Bundle(for:type(of:test)).url(forResource:"pride-and-prejudice-sample",withExtension:"epub"))
        let app = XCUIApplication()
        app.launchEnvironment["ALEXANDRIA_SIMULATOR_EPUB"] = try Data(contentsOf:fixture).base64EncodedString()
        app.launch()
        return app
    }
    static func book(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format:"label CONTAINS[c] 'Pride'")).firstMatch
    }
    static func capture(_ name: String, app: XCUIApplication, test: XCTestCase) {
        Thread.sleep(forTimeInterval:0.75) // Allow Readium reflow/native transitions before the visual artifact.
        let screenshot = app.screenshot()
        XCTAssertGreaterThan(screenshot.image.size.width,300)
        XCTAssertGreaterThan(screenshot.image.size.height,300)
        let attachment = XCTAttachment(screenshot:screenshot)
        attachment.name = name; attachment.lifetime = .keepAlways; test.add(attachment)
    }
    static func tab(_ title: String, app: XCUIApplication) {
        let tab = app.tabBars.buttons[title]
        if tab.exists { tab.tap() }
        else { app.buttons[title].firstMatch.tap() }
    }
    static func reveal(_ element: XCUIElement, app: XCUIApplication, attempts: Int = 5) {
        for _ in 0..<attempts {
            if element.exists && element.isHittable { return }
            if element.exists && element.frame.minY < app.frame.midY { app.swipeDown() }
            else { app.swipeUp() }
        }
    }
    static func ownIdentity(app: XCUIApplication) {
        tab("Settings",app:app)
        let create = app.buttons["Create a new identity"]
        XCTAssertTrue(create.waitForExistence(timeout:8)); reveal(create,app:app); create.tap()
        if !app.navigationBars["Back up your identity"].waitForExistence(timeout:2) {
            tab("Settings",app:app)
            let guidance = app.buttons["Secure backup guidance"]
            XCTAssertTrue(guidance.waitForExistence(timeout:5)); reveal(guidance,app:app); guidance.tap()
        }
        XCTAssertTrue(app.navigationBars["Back up your identity"].waitForExistence(timeout:8))
        // Never reveal or copy even a disposable test secret into screenshots.
        app.buttons["Done"].tap()
        // A newly created identity has a separate library. Relaunch reruns the simulator-only import hook.
        app.terminate(); app.launch()
        XCTAssertTrue(book(in:app).waitForExistence(timeout:20))
        tab("Settings",app:app)
    }
}

final class ReaderUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    func testForegroundOfflineReaderAndControls() throws {
        let app = try AlexandriaUIFixture.launch(test:self)
        let book = AlexandriaUIFixture.book(in:app)
        XCTAssertTrue(book.waitForExistence(timeout:20)); book.tap()
        let bookmark = app.buttons["addBookmark"]
        XCTAssertTrue(bookmark.waitForExistence(timeout:20))
        let web = app.webViews.firstMatch; XCTAssertTrue(web.waitForExistence(timeout:20))
        XCTAssertTrue(web.staticTexts.firstMatch.waitForExistence(timeout:20))
        bookmark.tap()

        app.buttons["Appearance"].tap()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout:8))
        let size = app.sliders.firstMatch
        XCTAssertTrue(size.waitForExistence(timeout:8))
        size.adjust(toNormalizedSliderPosition:0.2) // 100%, Readium multiplier must remain 1.0.
        AlexandriaUIFixture.capture("Native typography controls",app:app,test:self)
        app.buttons["Done"].tap()
        XCTAssertTrue(web.waitForExistence(timeout:8))
        AlexandriaUIFixture.capture("Readable EPUB at 100 percent",app:app,test:self)
        // Inspect real rendered accessibility bounds as well as retaining an image for visual review.
        let visibleText = web.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.frame.intersects(web.frame) && $0.label.count > 15 }
        XCTAssertFalse(visibleText.isEmpty,"The viewport must contain readable EPUB text")
        XCTAssertTrue(visibleText.contains { $0.frame.width > 80 && $0.frame.height > 8 },"Rendered EPUB text must have real on-screen bounds")

        app.buttons["Appearance"].tap()
        XCTAssertTrue(size.waitForExistence(timeout:5)); size.adjust(toNormalizedSliderPosition:0.6) // 150%.
        app.buttons["Done"].tap()
        AlexandriaUIFixture.capture("Readable EPUB at 150 percent",app:app,test:self)

        app.buttons["Reading progress"].tap()
        let progress = app.sliders["readingProgress"]
        XCTAssertTrue(progress.waitForExistence(timeout:8)); progress.adjust(toNormalizedSliderPosition:0.35)
        AlexandriaUIFixture.capture("Native progress navigation",app:app,test:self)
        app.buttons["Go to position"].tap()
        XCTAssertTrue(bookmark.waitForExistence(timeout:8))
        app.buttons["Annotations"].tap()
        XCTAssertTrue(app.staticTexts["Bookmarks"].waitForExistence(timeout:8))
        app.buttons["Done"].tap()
        app.terminate(); app.launch()
        XCTAssertTrue(book.waitForExistence(timeout:15)); book.tap()
        XCTAssertTrue(bookmark.waitForExistence(timeout:15))
        AlexandriaUIFixture.capture("Offline reader after relaunch",app:app,test:self)
    }
}
