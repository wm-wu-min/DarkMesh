import XCTest

final class LayerPanelTests: XCTestCase {
    func testScrollLayers() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let open = app.buttons["openLayers"]
            XCTAssertTrue(open.waitForExistence(timeout: 10))
            open.tap()
            let done = app.buttons["完成"]
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            let bottom = app.buttons["resetSpace"]
            let top = app.buttons["线框"]
            XCTAssertTrue(top.waitForExistence(timeout: 5))
            let form = app.collectionViews.firstMatch
            XCTAssertTrue(form.waitForExistence(timeout: 5))
            if orientation == .landscapeLeft { XCTAssertFalse(bottom.isHittable) }
            for _ in 0..<6 where !bottom.isHittable { form.swipeUp() }
            XCTAssertTrue(bottom.isHittable)
            for _ in 0..<6 where !top.isHittable { form.swipeDown() }
            XCTAssertTrue(top.isHittable)
            XCTAssertTrue(done.isHittable)
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        }
    }
}
