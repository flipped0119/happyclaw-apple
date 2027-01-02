import XCTest

/// Image lightbox zoom on a real `UIScrollView` (#299): pinch, pan while zoomed, double tap,
/// and the 5× ceiling. The zoom level is read from the viewer's accessibility value.
final class HappyClawLightboxZoomUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func percent(_ element: XCUIElement) -> Int {
        let text = (element.value as? String) ?? ""
        return Int(text.filter(\.isNumber)) ?? -1
    }

    @MainActor
    private func waitForPercent(_ element: XCUIElement, timeout: TimeInterval = 4,
                                _ matches: @escaping (Int) -> Bool) -> Bool {
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            let text = (element.value as? String) ?? ""
            return matches(Int(text.filter(\.isNumber)) ?? -1)
        }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                                timeout: timeout) == .completed
    }

    @MainActor
    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testPinchPanAndDoubleTapZoomTheLightboxImage() throws {
        let app = XCUIApplication.happyClaw()
        app.launchArguments = ["--demo", "--open-chat", "--demo-rich-verify"]
        app.launch()

        // The rich verification turn (with an image attachment) is appended to the primary session.
        let primaryRow = app.buttons.matching(NSPredicate(format: "label CONTAINS 'HappyClaw'")).firstMatch
        let thumbnail = app.buttons["查看高清原图"].firstMatch
        if !thumbnail.waitForExistence(timeout: 12), primaryRow.exists { primaryRow.tap() }
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 12), "演示会话里应有图片附件")
        for _ in 0..<8 where !thumbnail.isHittable { app.swipeDown() }
        XCTAssertTrue(thumbnail.isHittable)
        thumbnail.tap()

        let zoom = app.descendants(matching: .any)["hc-lightbox-zoom"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 8), "应打开可缩放的图片预览")
        XCTAssertEqual(percent(zoom), 100)
        snapshot("1-fitted")

        // XCUITest's synthesized pinch moves the fingers less than `scale` suggests; any clear
        // zoom-in proves the pinch reached the scroll view instead of being eaten by a pan.
        zoom.pinch(withScale: 3, velocity: 2)
        XCTAssertTrue(waitForPercent(zoom) { $0 >= 120 }, "双指捏合应放大，当前 \(percent(zoom))%")
        let pinched = percent(zoom)
        snapshot("2-pinched-\(pinched)")

        // One finger pans the zoomed image instead of dismissing or resetting it.
        zoom.swipeLeft()
        zoom.swipeUp()
        XCTAssertTrue(waitForPercent(zoom) { abs($0 - pinched) <= 5 }, "放大后拖动不应改变缩放")
        snapshot("3-panned")

        zoom.doubleTap()
        XCTAssertTrue(waitForPercent(zoom) { $0 == 100 }, "放大时双击应回到 1×")
        zoom.doubleTap()
        XCTAssertTrue(waitForPercent(zoom) { (240...260).contains($0) }, "1× 时双击应放大到约 2.5×")
        snapshot("4-double-tap")

        // Keep pinching past the ceiling: the zoom rubber-bands back and settles at 5×.
        for _ in 0..<6 where percent(zoom) < 500 {
            zoom.pinch(withScale: 8, velocity: 8)
        }
        XCTAssertTrue(waitForPercent(zoom) { $0 == 500 }, "最大 5×，当前 \(percent(zoom))%")
        snapshot("5-max")

        let close = app.buttons["关闭图片预览"]
        XCTAssertTrue(close.isHittable, "缩放后顶部按钮仍可点")
        close.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: zoom)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 4), .completed, "关闭后预览应收起")
    }
}
