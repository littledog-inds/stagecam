import CoreGraphics
import XCTest

/// Shared base class and geometry / interaction assertion helpers for `StageCamUITests`.
@MainActor
class StageCamUITestCase: XCTestCase {
    struct NamedFrame {
        let name: String
        let frame: CGRect
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    @discardableResult
    func launchApp(
        scenario: String,
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-qa-scenario=\(scenario)"] + extraArguments
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(
            window.waitForExistence(timeout: 10),
            "Expected StageCam main window to appear for scenario '\(scenario)'"
        )
        return app
    }

    func viewportBounds(in app: XCUIApplication) -> CGRect {
        let windowFrame = app.windows.firstMatch.frame
        if !windowFrame.isEmpty {
            return windowFrame
        }
        return app.frame
    }

    func isCompactWidth(in app: XCUIApplication) -> Bool {
        viewportBounds(in: app).width < 600
    }

    func attachScreenshot(named name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Asserts that `frame` is non-empty and completely inside `viewport` (within `tolerance` pt).
    func assertWithinViewport(
        frame: CGRect,
        viewport: CGRect,
        tolerance: CGFloat = 2.0,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(
            frame.isEmpty,
            "\(description): expected non-empty frame, got \(NSCoder.string(for: frame))",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            frame.minX,
            viewport.minX - tolerance,
            "\(description): clipped on leading edge (minX=\(frame.minX) < viewport.minX=\(viewport.minX))",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            frame.maxX,
            viewport.maxX + tolerance,
            "\(description): clipped on trailing edge (maxX=\(frame.maxX) > viewport.maxX=\(viewport.maxX))",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            frame.minY,
            viewport.minY - tolerance,
            "\(description): clipped on top edge (minY=\(frame.minY) < viewport.minY=\(viewport.minY))",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            frame.maxY,
            viewport.maxY + tolerance,
            "\(description): clipped on bottom edge (maxY=\(frame.maxY) > viewport.maxY=\(viewport.maxY))",
            file: file,
            line: line
        )
    }

    /// Asserts that a single-line badge, pill, timer, or button stays strictly within single-line height
    /// bounds and does not contain unexpected line breaks or soft hyphens.
    func assertSingleLine(
        frame: CGRect,
        label: String,
        maxHeight: CGFloat,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThan(
            frame.height,
            0,
            "\(description): expected positive height",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            frame.height,
            maxHeight,
            "\(description): height \(String(format: "%.1f", frame.height)) pt exceeded single-line cap \(String(format: "%.1f", maxHeight)) pt (possible vertical wrapping/scrunching)",
            file: file,
            line: line
        )
        XCTAssertFalse(
            label.contains("\n"),
            "\(description): label unexpectedly wrapped with newline: '\(label)'",
            file: file,
            line: line
        )
        XCTAssertFalse(
            label.contains("\u{00AD}"),
            "\(description): label unexpectedly hyphenated: '\(label)'",
            file: file,
            line: line
        )
    }

    /// Asserts minimum hittable bounds (default Apple HIG >= 44x44 pt with 0.5 pt rounding tolerance).
    func assertMinimumHitTarget(
        frame: CGRect,
        minWidth: CGFloat = 44,
        minHeight: CGFloat = 44,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let roundingTolerance: CGFloat = 0.5
        XCTAssertGreaterThanOrEqual(
            frame.width,
            minWidth - roundingTolerance,
            "\(description): width \(String(format: "%.1f", frame.width)) pt is below minimum \(minWidth) pt hit target",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            frame.height,
            minHeight - roundingTolerance,
            "\(description): height \(String(format: "%.1f", frame.height)) pt is below minimum \(minHeight) pt hit target",
            file: file,
            line: line
        )
    }

    /// Pairwise verifies that no two sibling interactive frames overlap beyond `tolerance` pt.
    func assertNoSiblingOverlap(
        _ items: [NamedFrame],
        tolerance: CGFloat = 1.0,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard items.count >= 2 else { return }
        for i in 0 ..< items.count {
            for j in (i + 1) ..< items.count {
                let a = items[i]
                let b = items[j]
                let intersection = a.frame.intersection(b.frame)
                if !intersection.isNull && intersection.width > tolerance && intersection.height > tolerance {
                    XCTFail(
                        "\(context): sibling controls '\(a.name)' (\(NSCoder.string(for: a.frame))) and '\(b.name)' (\(NSCoder.string(for: b.frame))) overlap by \(String(format: "%.1fx%.1f", intersection.width, intersection.height)) pt",
                        file: file,
                        line: line
                    )
                }
            }
        }
    }

    func tapControl(_ element: XCUIElement, timeout: TimeInterval = 6, description: String) {
        XCTAssertTrue(
            element.waitForExistence(timeout: timeout),
            "Expected '\(description)' to exist before tap"
        )
        XCTAssertTrue(
            element.isHittable,
            "Expected '\(description)' to be hittable before tap (frame=\(NSCoder.string(for: element.frame)))"
        )
        element.tap()
    }

    /// Cancels a SwiftUI `.confirmationDialog` safely on both iPhone (explicit "Keep Recording"
    /// cancel button in action sheet) and iPad (popover backdrop dismissal, where iPadOS omits
    /// `.cancel` role buttons inside popovers).
    func cancelStopConfirmationDialog(in app: XCUIApplication) {
        let keepRecording = app.buttons["Keep Recording"]
        if keepRecording.exists && keepRecording.isHittable {
            keepRecording.tap()
            return
        }
        // iPadOS confirmationDialog popover: tap outside the popover in the top-left corner to dismiss.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.08)).tap()
    }

    /// Scrolls the main vertical camera list until `element` is both present and hittable.
    /// Uses explicit vertical drag coordinates in the camera wall region so horizontal ScrollViews
    /// (such as iPhone's top-bar alert chips or compact utility bar) are never mistakenly targeted.
    func scrollVerticallyToReveal(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 8
    ) {
        // With critical banners and the fixed transport visible, less than half
        // the phone screen is scrollable. Avoid flinging the next header past it.
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let centerY = (upper.screenPoint.y + lower.screenPoint.y) / 2
        for _ in 0 ..< maxSwipes {
            let frame = element.exists ? element.frame : .zero
            if !frame.isEmpty && element.isHittable { return }
            // A lazy list may not expose the next card until we move forward.
            let above = !frame.isEmpty && frame.midY < centerY
            let (start, end) = above ? (upper, lower) : (lower, upper)
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
    }

    /// On compact iPhone widths, `compactUtilityBar` is a horizontal ScrollView; swipe it left
    /// until trailing controls (Audio, Activity Log, Preferences) become hittable.
    func revealCompactUtilityControl(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 4
    ) {
        guard isCompactWidth(in: app) else { return }
        if element.exists && element.isHittable {
            return
        }
        // Swipe horizontally across the compact utility strip near the top below the status/nav bar.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.20))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.20))
        for _ in 0 ..< maxSwipes {
            if element.exists && element.isHittable {
                return
            }
            start.press(forDuration: 0.05, thenDragTo: end)
        }
    }

    /// Opens a Show Tool sheet on either regular-width iPad (Show Tools toolbar menu)
    /// or compact-width iPhone (compact utility bar button).
    func openShowTool(
        in app: XCUIApplication,
        iPadMenuItemLabel: String,
        compactButtonLabel: String
    ) {
        if isCompactWidth(in: app) {
            let direct = app.buttons[compactButtonLabel]
            revealCompactUtilityControl(direct, in: app)
            tapControl(direct, description: compactButtonLabel)
        } else {
            let menu = app.buttons["Show tools: pre-show checklist, presets, stealth, director, and clips"]
            tapControl(menu, description: "Show Tools menu")
            let item = app.buttons[iPadMenuItemLabel]
            tapControl(item, description: "Show Tools -> \(iPadMenuItemLabel)")
        }
    }

    func dismissSheetWithDone(in app: XCUIApplication, context: String) {
        let done = app.navigationBars.buttons["Done"].firstMatch
        if done.waitForExistence(timeout: 4) && done.isHittable {
            done.tap()
            return
        }
        let fallbackDone = app.buttons["Done"].firstMatch
        tapControl(fallbackDone, description: "Done button for \(context)")
    }

    func startAllButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'eligible camera'")).firstMatch
    }

    func stopAllButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'rolling camera'")).firstMatch
    }

    func activityLogButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Activity Log'")).firstMatch
    }
}
