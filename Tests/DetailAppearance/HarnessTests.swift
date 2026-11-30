import XCTest
import UIKit

final class DetailHarnessTests: XCTestCase {
    @MainActor func testHistoryCardTapHoldAndScroll() {
        let app = XCUIApplication()
        app.launchArguments = ["historyCard"]
        app.launch()
        let card = app.buttons["history.card"]
        let plays = app.staticTexts["history.playCount"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertEqual(plays.label, "1")
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.9)).tap()
        XCTAssertEqual(plays.label, "2")
        card.press(forDuration: 0.8)
        let close = app.buttons["关闭"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(plays.waitForExistence(timeout: 5))
        XCTAssertEqual(plays.label, "2")
        card.swipeLeft()
        XCTAssertEqual(plays.label, "2")
    }

    @MainActor private func launch(orientation: UIDeviceOrientation, accessibility: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        if accessibility { app.launchArguments = ["accessibility"] }
        app.launch()
        let ready = app.staticTexts["fixture.imageStatus"]
        XCTAssertTrue(ready.waitForExistence(timeout: 20))
        expectation(for: NSPredicate(format: "label == %@", "images ready"), evaluatedWith: ready)
        waitForExpectations(timeout: 20)
        XCUIDevice.shared.orientation = orientation
        let window = app.windows.firstMatch
        let deadline = Date().addingTimeInterval(8)
        while (window.frame.width > window.frame.height) != orientation.isLandscape, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(window.frame.width > window.frame.height, orientation.isLandscape)
        return app
    }
    @MainActor private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    @MainActor private func checkTargets(_ app: XCUIApplication) {
        let window = app.windows.firstMatch.frame
        for name in ["play", "sources", "link", "calendar", "more"] {
            let button = app.buttons["fixture." + name]
            XCTAssertTrue(button.exists && button.isHittable, "Missing visible action: \(name)")
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.minX, window.minX)
            XCTAssertLessThanOrEqual(button.frame.maxX, window.maxX + 0.5)
        }
    }
    @MainActor func testLandscapeHeaderFitsAndImagesLoad() {
        let app = launch(orientation: .landscapeLeft)
        checkTargets(app)
        let title = app.descendants(matching: .any)["fixture.title"]
        XCTAssertEqual(title.label, "凡人修仙传")
        XCTAssertFalse(title.frame.isNull || title.frame.isInfinite, "The logo must expose a real accessible title frame on iOS 16")
        XCTAssertLessThan(title.frame.midX, app.buttons["fixture.play"].frame.midX)
        attach("detail-landscape-ipad", app: app)
        app.buttons["fixture.play"].tap()
        XCTAssertEqual(app.staticTexts["fixture.action"].label, "play")
        for name in ["sources", "link", "calendar", "more"] {
            app.buttons["fixture." + name].tap(); XCTAssertEqual(app.staticTexts["fixture.action"].label, name)
        }
    }

    @MainActor func testCenteredPlaybackAndEpisodeToolbar() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["episodeHeader"]
        app.launch()
        let play = app.buttons["play"]
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        XCTAssertEqual(play.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 2)
        play.tap()
        XCTAssertEqual(app.staticTexts["lastAction"].label, "play")
        let title = app.staticTexts["剧集 · 205"]
        let source = app.buttons["夸克无限"]
        XCTAssertEqual(title.frame.midY, source.frame.midY, accuracy: 2)
        XCTAssertLessThan(title.frame.maxX, source.frame.minX)
        let symbols = ["rectangle.stack", "arrow.down.circle", "calendar", "ellipsis", "list.bullet", "arrow.up.arrow.down"]
        var previous = source.frame.maxX
        for symbol in symbols {
            let tool = app.buttons[symbol]
            XCTAssertEqual(tool.frame.midY, title.frame.midY, accuracy: 2)
            XCTAssertGreaterThan(tool.frame.minX, previous)
            previous = tool.frame.maxX
        }
        source.tap()
        XCTAssertTrue(app.staticTexts["剧集 · 202"].exists)
        attach("episode-header-landscape", app: app)
        app.buttons["缩小窗口"].tap()
        XCTAssertGreaterThan(app.buttons["list.bullet"].frame.minY, app.buttons["ellipsis"].frame.maxY)
        for symbol in symbols {
            let tool = app.buttons[symbol]
            XCTAssertTrue(tool.isHittable)
            tool.tap()
            XCTAssertEqual(app.staticTexts["lastAction"].label, symbol)
        }
        attach("episode-header-narrow", app: app)
    }
    @MainActor func testPortraitHeaderKeepsEveryActionVisible() {
        let app = launch(orientation: .portrait)
        checkTargets(app)
        attach("detail-portrait-ipad", app: app)
    }
    @MainActor func testAccessibilityHeaderStacksWithoutOverflow() {
        let app = launch(orientation: .landscapeLeft, accessibility: true)
        checkTargets(app)
        attach("detail-accessibility-ipad", app: app)
    }
    @MainActor func testCompleteCacheFillsTheTrackAndClearingUpdatesIt() {
        let app = launch(orientation: .landscapeLeft)
        let track = app.otherElements["fixture.cacheTrack"]
        XCTAssertTrue(track.exists)
        let point = CGPoint(x: track.frame.minX + track.frame.width * 0.8, y: track.frame.midY)
        let before = brightness(XCUIScreen.main.screenshot(), at: point, window: app.windows.firstMatch.frame)
        attach("cache-complete-track", app: app)
        app.buttons["fixture.clearCache"].tap()
        XCTAssertEqual(track.value as? String, "partial")
        let after = brightness(XCUIScreen.main.screenshot(), at: point, window: app.windows.firstMatch.frame)
        XCTAssertGreaterThan(before, after + 0.08, "The far end of a complete cache must actually be painted")
        attach("cache-cleared-track", app: app)
        let cleared = XCUIScreen.main.screenshot()
        app.buttons["fixture.partialCache"].tap()
        let partial = XCUIScreen.main.screenshot()
        for (fraction, cached) in [(0.5, true), (0.7, false), (0.825, true)] {
            let sample = CGPoint(x: track.frame.minX + track.frame.width * fraction, y: track.frame.midY)
            let change = brightness(partial, at: sample, window: app.windows.firstMatch.frame)
                - brightness(cleared, at: sample, window: app.windows.firstMatch.frame)
            if cached { XCTAssertGreaterThan(change, 0.08) }
            else { XCTAssertLessThan(abs(change), 0.04) }
        }
        app.buttons["fixture.completeCache"].tap()
        XCTAssertEqual(track.value as? String, "complete")
    }
    @MainActor func testRepairingTMDBSettingsRetriesTheSameAvatarURL() {
        let app = launch(orientation: .landscapeLeft)
        let attempts = app.staticTexts["fixture.avatarRequests"]
        expectation(for: NSPredicate(format: "label != %@", "0"), evaluatedWith: attempts)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(app.staticTexts["fixture.avatarStatus"].label, "avatar waiting")
        let avatar = app.descendants(matching: .any)["fixture.avatar"].frame
        XCTAssertFalse(avatar.isNull || avatar.isInfinite || avatar.isEmpty, "The avatar must have a visible finite frame")
        guard !avatar.isNull && !avatar.isInfinite && !avatar.isEmpty else { return }
        let point = CGPoint(x: avatar.midX, y: avatar.midY)
        let before = brightness(XCUIScreen.main.screenshot(), at: point, window: app.windows.firstMatch.frame)
        app.buttons["fixture.retryAvatar"].tap()
        expectation(for: NSPredicate(format: "label == %@", "avatar ready"), evaluatedWith: app.staticTexts["fixture.avatarStatus"])
        waitForExpectations(timeout: 10)
        XCTAssertGreaterThanOrEqual(Int(attempts.label) ?? 0, 2, "The repaired configuration must start another actual image request")
        let after = brightness(XCUIScreen.main.screenshot(), at: point, window: app.windows.firstMatch.frame)
        XCTAssertGreaterThan(after, before + 0.2, "The downloaded avatar must actually replace its placeholder")
        attach("avatar-after-settings-repair", app: app)
    }
    @MainActor private func brightness(_ screenshot: XCUIScreenshot, at point: CGPoint, window: CGRect) -> Double {
        let snapshot = screenshot.image
        let image = UIGraphicsImageRenderer(size: snapshot.size).image { _ in snapshot.draw(at: .zero) }.cgImage!
        let scale = CGFloat(image.width) / window.width
        let pixel = image.cropping(to: CGRect(x: point.x * scale, y: point.y * scale, width: 1, height: 1))!
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (Double(bytes[0]) * 0.2126 + Double(bytes[1]) * 0.7152 + Double(bytes[2]) * 0.0722) / 255
    }
}
