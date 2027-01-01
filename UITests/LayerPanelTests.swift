import XCTest

final class LayerPanelTests: XCTestCase {
    func testMemoryIsIndependentOfRescan() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let layers = app.buttons["openLayers"]
        XCTAssertTrue(layers.waitForExistence(timeout:10))
        layers.tap()
        app.buttons["高级调节"].tap()
        let permanent = app.switches["permanentMemory"].firstMatch
        XCTAssertTrue(permanent.waitForExistence(timeout:5))
        let rescan = app.switches["rescanChanges"].firstMatch
        XCTAssertTrue(rescan.waitForExistence(timeout:5))
        func toggle(_ control:XCUIElement) {
            control.coordinate(withNormalizedOffset:CGVector(dx:0.92,dy:0.5)).tap()
        }
        let original = rescan.value as? String
        let duration = app.sliders["保留时长"]
        if !duration.exists { toggle(permanent) }
        if !duration.waitForExistence(timeout:3) {
            XCTFail(String(app.debugDescription.prefix(5000)))
            return
        }
        duration.adjust(toNormalizedSliderPosition:0.8)
        let time = duration.value as? String
        toggle(permanent)
        XCTAssertTrue(duration.waitForNonExistence(timeout:4))
        XCTAssertTrue(rescan.isEnabled)
        XCTAssertEqual(rescan.value as? String,original)
        toggle(rescan)
        XCTAssertNotEqual(rescan.value as? String,original)
        toggle(rescan)
        let budget = app.sliders["每层点云容量"]
        let rolling = app.switches["dynamicBudget"].firstMatch
        XCTAssertTrue(rolling.waitForExistence(timeout:4))
        if !budget.exists { toggle(rolling) }
        XCTAssertTrue(budget.waitForExistence(timeout:4))
        toggle(rolling)
        XCTAssertTrue(budget.waitForNonExistence(timeout:4))
        XCTAssertTrue(app.staticTexts["累计回收"].waitForExistence(timeout:4))
        XCTAssertEqual(rescan.value as? String,original)
        toggle(rolling)
        XCTAssertTrue(budget.waitForExistence(timeout:4))
        let before = budget.value as? String
        budget.adjust(toNormalizedSliderPosition:before == "192 万点" ? 0.4 : 1)
        XCTAssertNotEqual(budget.value as? String,before)
        toggle(permanent)
        XCTAssertTrue(duration.waitForExistence(timeout:3))
        XCTAssertEqual(duration.value as? String,time)
        toggle(permanent)
    }

    func testPositioningSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let layers = app.buttons["openLayers"]
        XCTAssertTrue(layers.waitForExistence(timeout:10))
        layers.tap()
        app.buttons["高级调节"].tap()
        app.buttons["定位与极暗环境"].firstMatch.tap()
        XCTAssertTrue(app.switches["主画面显示定位详情"].firstMatch.waitForExistence(timeout:5))
        app.buttons["极暗自适应"].tap()
        app.buttons["手动曝光"].tap()
        for name in ["曝光时间","感光度"] {
            let slider = app.sliders[name]
            XCTAssertTrue(slider.waitForExistence(timeout:5))
            let previous = slider.value as? String
            slider.adjust(toNormalizedSliderPosition:0.6)
            XCTAssertNotEqual(previous,slider.value as? String)
            slider.adjust(toNormalizedSliderPosition:0.2)
        }
        app.buttons["系统自动"].tap()
        XCTAssertTrue(app.sliders["曝光时间"].waitForNonExistence(timeout:5))
        app.buttons["深度惯性"].tap()
        XCTAssertTrue(app.switches["磁场辅助航向"].firstMatch.waitForExistence(timeout:5))
        let form = app.collectionViews.firstMatch
        let recalibrate = app.buttons["重新静止校准"].firstMatch
        for _ in 0..<3 where !recalibrate.exists || !recalibrate.isHittable {
            form.swipeUp(velocity:.slow)
        }
        XCTAssertTrue(recalibrate.isHittable)
        recalibrate.tap()
        XCTAssertTrue(app.sliders["最长推算时间"].waitForExistence(timeout:3))
        XCTAssertTrue(app.switches["深度特征点匹配"].firstMatch.waitForExistence(timeout:3))
        XCTAssertTrue(app.switches["相机纹理与深度联合匹配"].firstMatch.waitForExistence(timeout:3))
        let guardSwitch = app.switches["极暗位姿核验"].firstMatch
        for _ in 0..<2 where !guardSwitch.isHittable { form.swipeUp(velocity:.slow) }
        XCTAssertTrue(guardSwitch.isHittable)
        let initial = guardSwitch.value as? String
        // SwiftUI exposes both the row and the trailing UISwitch as a switch.
        // Tap the control, then wait for the bound value to propagate.
        let knob = guardSwitch.coordinate(withNormalizedOffset:CGVector(dx:0.91,dy:0.5))
        knob.tap()
        let changed = XCTNSPredicateExpectation(predicate:NSPredicate(format:"value != %@",initial ?? ""),object:guardSwitch)
        wait(for:[changed],timeout:3)
        knob.tap()
        let restored = XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@",initial ?? ""),object:guardSwitch)
        wait(for:[restored],timeout:3)
        for _ in 0..<3 where !app.buttons["仅 ARKit"].isHittable { form.swipeDown(velocity:.slow) }
        app.buttons["仅 ARKit"].tap()
        XCTAssertTrue(app.switches["磁场辅助航向"].firstMatch.waitForNonExistence(timeout:5))
        app.buttons["自动融合"].tap()
    }

    func testNightTuning() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let layers = app.buttons["openLayers"]
        XCTAssertTrue(layers.waitForExistence(timeout:10))
        layers.tap()
        let preset = app.buttons["spectrumPreset"]
        XCTAssertTrue(preset.waitForExistence(timeout:5))
        preset.tap()
        app.buttons["边看边调"].tap()
        XCTAssertTrue(app.buttons["完成调节"].waitForExistence(timeout:5))
        for name in ["仅模型","仅实时","实时＋模型"] {
            let button = app.buttons[name]
            button.tap()
            XCTAssertTrue(button.isSelected)
        }
        app.buttons["近端红色"].tap()
        let slider = app.sliders["近端红色"]
        XCTAssertTrue(slider.waitForExistence(timeout:4))
        slider.adjust(toNormalizedSliderPosition:0.45)
        app.buttons["完成调节"].tap()
        layers.tap()
        app.buttons["高级调节"].tap()
        let form = app.collectionViews.firstMatch
        let steps = app.switches["阶面衔接"].firstMatch
        for _ in 0..<10 {
            if steps.exists && steps.isHittable { break }
            let start = form.coordinate(withNormalizedOffset:CGVector(dx:0.025,dy:0.79))
            let end = form.coordinate(withNormalizedOffset:CGVector(dx:0.025,dy:0.22))
            start.press(forDuration:0.05,thenDragTo:end,withVelocity:.slow,thenHoldForDuration:0.15)
        }
        XCTAssertTrue(steps.isHittable)
    }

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
