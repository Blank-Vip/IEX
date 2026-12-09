import XCTest

final class TailscaleSettingsUITests: XCTestCase {
    @MainActor
    func testChineseSettingsEntryAndNativeNodeStatus() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: ProcessInfo.processInfo.environment["ZE_LAYOUT_BUNDLE"]!)
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()

        let settings = app.buttons["settings.open"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15), app.debugDescription)
        settings.tap()

        let section = app.staticTexts["服务器与连接"]
        for _ in 0..<8 where !section.exists || !section.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(section.isHittable, app.debugDescription)

        let sectionScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sectionScreenshot.name = "zh-Hans-settings-servers-and-connections"
        sectionScreenshot.lifetime = .keepAlways
        add(sectionScreenshot)

        let entry = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Tailscale")
        ).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10), app.debugDescription)
        for _ in 0..<3 where !entry.isHittable { app.swipeUp() }
        XCTAssertTrue(entry.isHittable, app.debugDescription)
        entry.tap()

        let heading = app.navigationBars["Tailscale"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["连接状态"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.switches.matching(
            NSPredicate(format: "label CONTAINS %@", "启用 Tailscale")
        ).firstMatch.waitForExistence(timeout: 5), app.debugDescription)

        let settingsScreenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        settingsScreenshot.name = "zh-Hans-tailscale-production-settings"
        settingsScreenshot.lifetime = .keepAlways
        add(settingsScreenshot)

        let stopped = app.staticTexts["已停止"]
        let connected = app.staticTexts["已连接"]
        let stateAppeared = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in stopped.exists || connected.exists },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [stateAppeared], timeout: 12), .completed,
                       "The production settings page must read status from the linked tsnet Go library")

        let stateEvidence = XCTAttachment(string: stopped.exists ? "stopped" : "connected")
        stateEvidence.name = "tailscale-go-bridge-status.json"
        stateEvidence.lifetime = .keepAlways
        add(stateEvidence)
    }
}
