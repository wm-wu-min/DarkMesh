import XCTest

final class LayerPanelTests: XCTestCase {
    func testMapLayerActions() {
        let app = XCUIApplication()
        app.launch()
        let map = app.buttons["地图"]
        XCTAssertTrue(map.waitForExistence(timeout:10))
        map.tap()
        app.buttons["openLayers"].tap()
        XCTAssertTrue(app.buttons["三点对齐并补扫"].waitForExistence(timeout:5))
        let form = app.collectionViews.firstMatch
        let bottom = app.buttons["resetSpace"]
        for _ in 0..<4 where !bottom.exists || !bottom.isHittable { form.swipeUp() }
        bottom.tap()
        let destructive = app.buttons["重建坐标系并清空项目"]
        XCTAssertTrue(destructive.waitForExistence(timeout:5))
        // New compact confirmation popovers dismiss by tapping outside.
        let cancel = app.buttons["取消"]
        if cancel.exists { cancel.tap() }
        else { app.coordinate(withNormalizedOffset:CGVector(dx:0.18,dy:0.35)).tap() }
        XCTAssertTrue(destructive.waitForNonExistence(timeout:5))
        XCTAssertTrue(app.buttons["地图"].isSelected)
    }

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
