import XCTest

/// Functional end-to-end interaction QA exercising every critical live-show workflow,
/// safety confirmation dialog, popover, zoom selector, and navigation path in StageCam.
@MainActor
final class StageCamFunctionalUITests: StageCamUITestCase {

    // MARK: - 1. Disconnected Connect & Connecting Cancel

    func testDisconnectedConnectAndCancelFlow() {
        let app = launchApp(scenario: "disconnected")

        // Pocket 3 starts in `.connecting` with a Cancel pill; tapping Cancel returns it to Disconnected.
        let cancelBtn = app.buttons["Cancel"]
        tapControl(cancelBtn, timeout: 8, description: "Cancel connecting Pocket 3")
        let connectP3 = app.buttons["Connect Pocket 3"]
        XCTAssertTrue(
            connectP3.waitForExistence(timeout: 6),
            "Cancelling connecting state should restore Connect Pocket 3 pill"
        )

        // Pocket 4 Pro starts `.disconnected`; tapping Connect connects and exposes the Record shutter.
        let connectP4P = app.buttons["Connect Pocket 4 Pro"]
        tapControl(connectP4P, description: "Connect Pocket 4 Pro")
        let shutterP4P = app.buttons["Start recording on Pocket 4 Pro"]
        XCTAssertTrue(
            shutterP4P.waitForExistence(timeout: 8),
            "Tapping Connect Pocket 4 Pro should transition tile to connected stopped state"
        )
    }

    // MARK: - 2. Per-Camera Record Start + Stop Confirmation Safety

    func testSingleCameraRecordStartAndStopConfirmationSafety() {
        let app = launchApp(scenario: "preview-collapsed")

        let startShutter = app.buttons["Start recording on Pocket 4 Pro"]
        tapControl(startShutter, timeout: 8, description: "Start recording on Pocket 4 Pro")

        let stopShutter = app.buttons["Stop recording on Pocket 4 Pro"]
        XCTAssertTrue(
            stopShutter.waitForExistence(timeout: 8),
            "Tapping Start shutter should confirm recording and morph shutter to Stop state"
        )

        // Tapping Stop shutter MUST present a confirmation dialog and never silently stop recording.
        tapControl(stopShutter, description: "Stop recording on Pocket 4 Pro")

        let confirmStop = app.buttons["Stop Recording"]
        XCTAssertTrue(
            confirmStop.waitForExistence(timeout: 5),
            "Expected destructive 'Stop Recording' confirmation button (never silently stops)"
        )
        if isCompactWidth(in: app) {
            XCTAssertTrue(
                app.buttons["Keep Recording"].exists,
                "Expected 'Keep Recording' cancel button on compact action sheet"
            )
        }

        attachScreenshot(named: "func-01-stop-confirmation-dialog")

        // Dismissing / choosing Keep Recording must leave the camera actively recording.
        cancelStopConfirmationDialog(in: app)
        XCTAssertTrue(
            stopShutter.waitForExistence(timeout: 5),
            "Cancelling Stop confirmation must keep Pocket 4 Pro actively recording"
        )

        // Now confirm Stop Recording and verify transition back to stopped.
        tapControl(stopShutter, description: "Stop recording on Pocket 4 Pro (second tap)")
        tapControl(app.buttons["Stop Recording"], description: "Confirm Stop Recording")
        XCTAssertTrue(
            startShutter.waitForExistence(timeout: 8),
            "Confirming Stop Recording should transition Pocket 4 Pro back to stopped"
        )
    }

    // MARK: - 3. Info Overlay Expand/Collapse & Optical/Digital Zoom Pills

    func testInfoOverlayToggleAndZoomPillSelection() {
        let app = launchApp(scenario: "preview-collapsed")

        let grabTab = app.buttons["camera-info-grab-tab.Pocket 4 Pro"]
        tapControl(grabTab, timeout: 8, description: "Expand info overlay for Pocket 4 Pro")

        let dismissBtn = app.buttons["camera-info-dismiss.Pocket 4 Pro"]
        XCTAssertTrue(
            dismissBtn.waitForExistence(timeout: 5),
            "Tapping grab tab should expand the slide-out Camera Info overlay"
        )

        tapControl(dismissBtn, description: "Collapse info overlay for Pocket 4 Pro")
        XCTAssertTrue(
            grabTab.waitForExistence(timeout: 5),
            "Tapping dismiss chevron should collapse the Camera Info overlay"
        )

        // Optical 3x stop on Pocket 4 Pro
        let optical3x = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'zoom-stop.Pocket 4 Pro.' AND label CONTAINS '3x'")
        ).firstMatch
        if optical3x.waitForExistence(timeout: 5) && optical3x.isHittable {
            optical3x.tap()
            let selectedPredicate = NSPredicate(format: "isSelected == true")
            let selectedExpectation = expectation(for: selectedPredicate, evaluatedWith: optical3x)
            wait(for: [selectedExpectation], timeout: 5)
        } else {
            XCTFail("Expected hittable 3x optical lens pill on Pocket 4 Pro")
        }

        // Digital 6x stop on Pocket 4 Pro (if visible inside current card strip width)
        let digital6x = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'zoom-stop.Pocket 4 Pro.' AND label CONTAINS '6x'")
        ).firstMatch
        if digital6x.exists && digital6x.isHittable {
            digital6x.tap()
            let selectedPredicate = NSPredicate(format: "isSelected == true")
            let selectedExpectation = expectation(for: selectedPredicate, evaluatedWith: digital6x)
            wait(for: [selectedExpectation], timeout: 5)
        }

        attachScreenshot(named: "func-02-zoom-selected")
    }

    // MARK: - 4. Clickable `!` Alert Popover -> Inspect Camera

    func testAlertBadgePopoverToInspectCamera() {
        let app = launchApp(scenario: "alerts-charging")

        let badge = app.buttons["camera-alert-badge.Osmo Nano"]
        tapControl(badge, timeout: 8, description: "Osmo Nano ! alert badge")

        let inspectBtn = app.buttons["camera-alert-popover.inspect"]
        XCTAssertTrue(
            inspectBtn.waitForExistence(timeout: 5),
            "Expected 'Inspect Camera' button inside camera alert popover"
        )
        attachScreenshot(named: "func-03-alert-popover")

        inspectBtn.tap()
        let inspectorNav = app.navigationBars["Osmo Nano"]
        XCTAssertTrue(
            inspectorNav.waitForExistence(timeout: 6),
            "Tapping Inspect Camera in alert popover should open CameraInspectorView for Osmo Nano"
        )
        attachScreenshot(named: "func-04-camera-inspector-from-alert")

        dismissSheetWithDone(in: app, context: "Camera Inspector")
    }

    // MARK: - 5. Global Start All & Stop All Confirmation Safety Flow

    func testGlobalStartAllAndStopAllConfirmationSafety() {
        let app = launchApp(scenario: "preview-collapsed")
        let cameras = ["Pocket 4 Pro", "Pocket 3", "Osmo Nano", "Action 6"]

        let startAll = startAllButton(in: app)
        let startAllReady = expectation(
            for: NSPredicate(format: "exists == true AND isEnabled == true AND isHittable == true AND label CONTAINS '4'"),
            evaluatedWith: startAll
        )
        wait(for: [startAllReady], timeout: 15)
        startAll.tap()

        let stopAll = stopAllButton(in: app)
        let allFourRollingExpectation = expectation(
            for: NSPredicate(format: "exists == true AND isEnabled == true AND label CONTAINS '4'"),
            evaluatedWith: stopAll
        )
        wait(for: [allFourRollingExpectation], timeout: 20)
        for camera in cameras {
            XCTAssertTrue(
                app.buttons["Stop recording on \(camera)"].waitForExistence(timeout: 8),
                "Start All must transition \(camera) to active recording"
            )
        }

        // Tapping Stop All MUST require explicit confirmation (never silently toggle).
        stopAll.tap()
        let confirmStopAll = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Stop 4 Camera'")
        ).firstMatch
        XCTAssertTrue(
            confirmStopAll.waitForExistence(timeout: 10),
            "Expected destructive 'Stop 4 Cameras' confirmation button (never silently stops)"
        )
        if isCompactWidth(in: app) {
            XCTAssertTrue(
                app.buttons["Keep Recording"].exists,
                "Expected Keep Recording cancel button on compact action sheet"
            )
        }

        attachScreenshot(named: "func-05-stop-all-dialog")

        // Cancelling confirmation must preserve ALL 4 active takes.
        cancelStopConfirmationDialog(in: app)
        XCTAssertTrue(stopAll.isEnabled && stopAll.label.contains("4"), "Cancelling Stop All must keep all 4 cameras rolling")
        for camera in cameras {
            XCTAssertTrue(
                app.buttons["Stop recording on \(camera)"].exists,
                "Cancelling Stop All must keep \(camera) actively recording"
            )
        }

        // Confirming Stop All halts all 4 rolling cameras and restores Start All (4).
        stopAll.tap()
        tapControl(confirmStopAll, timeout: 10, description: "Confirm Stop 4 Cameras")
        let allFourStoppedExpectation = expectation(
            for: NSPredicate(format: "exists == true AND isEnabled == true AND label CONTAINS '4'"),
            evaluatedWith: startAll
        )
        wait(for: [allFourStoppedExpectation], timeout: 20)
        for camera in cameras {
            XCTAssertTrue(
                app.buttons["Start recording on \(camera)"].waitForExistence(timeout: 8),
                "Confirmed Stop All must transition \(camera) back to stopped"
            )
        }
    }

    // MARK: - 6. Core Screen Navigation Matrix (Woodstock, Inspector, Show Tools, Activity Log, Preferences, Gear, About/What's New)

    func testCoreScreenNavigationMatrix() {
        let app = launchApp(scenario: "recording")

        let p4pStop = app.buttons["Stop recording on Pocket 4 Pro"]
        XCTAssertTrue(p4pStop.waitForExistence(timeout: 8))

        // 1. Controls -> Woodstock Mosaic -> reveal HUD -> back to Controls
        let woodstockBtn = app.buttons["Open pure-video Woodstock mosaic"]
        XCTAssertTrue(woodstockBtn.waitForExistence(timeout: 6), "Expected Woodstock switcher button")
        // Tap by explicit coordinate inside the toolbar pill so iOS 26 Liquid Glass toolbar chrome dispatches reliably.
        woodstockBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let woodstockPane = app.buttons.matching(
            NSPredicate(format: "label CONTAINS 'Pocket 4 Pro' AND NOT label CONTAINS 'recording on' AND NOT label CONTAINS 'controls for' AND NOT label CONTAINS 'overlay for' AND NOT label CONTAINS 'Options for'")
        ).firstMatch
        XCTAssertTrue(woodstockPane.waitForExistence(timeout: 8), "Expected Woodstock Mosaic camera pane to appear")
        attachScreenshot(named: "nav-01-woodstock-mosaic")

        // Woodstock starts chrome-free (`hudVisible = false`); tap center to reveal HUD and exit to Controls.
        let exitWoodstock = app.buttons["Controls"].firstMatch
        if !exitWoodstock.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(exitWoodstock.waitForExistence(timeout: 6), "Expected Woodstock Mosaic Controls exit button after HUD tap")
        exitWoodstock.tap()
        XCTAssertTrue(p4pStop.waitForExistence(timeout: 6), "Expected return to Controls screen from Woodstock")

        // 2. Camera Inspector
        let inspectP4P = app.buttons["Open camera controls for Pocket 4 Pro"]
        tapControl(inspectP4P, description: "Open Camera Inspector for Pocket 4 Pro")
        XCTAssertTrue(app.navigationBars["Pocket 4 Pro"].waitForExistence(timeout: 6), "Expected Camera Inspector nav bar")
        attachScreenshot(named: "nav-02-camera-inspector")
        dismissSheetWithDone(in: app, context: "Camera Inspector")

        // 3. Venue Sound Check
        openShowTool(
            in: app,
            iPadMenuItemLabel: "Sound Check & Audio Presets",
            compactButtonLabel: "Open Sound Check and Venue Audio Presets"
        )
        XCTAssertTrue(
            app.navigationBars["Sound Check & Audio Presets"].waitForExistence(timeout: 6),
            "Expected Venue Sound Check screen"
        )
        attachScreenshot(named: "nav-03-sound-check")
        dismissSheetWithDone(in: app, context: "Venue Sound Check")

        // 4. Pre-Show Checklist & LTC
        openShowTool(
            in: app,
            iPadMenuItemLabel: "Pre-Show Checklist & LTC",
            compactButtonLabel: "Open Pre-Show Checklist and LTC sync"
        )
        XCTAssertTrue(
            app.navigationBars["Pre-Show & Sync"].waitForExistence(timeout: 6),
            "Expected Pre-Show Checklist screen"
        )
        attachScreenshot(named: "nav-04-preshow-checklist")
        dismissSheetWithDone(in: app, context: "Pre-Show Checklist")

        // 5. Media Offload
        openShowTool(
            in: app,
            iPadMenuItemLabel: "Wireless Clips & Offload",
            compactButtonLabel: "Wireless clip and proxy offload"
        )
        XCTAssertTrue(
            app.navigationBars["Wireless Clip Offload"].waitForExistence(timeout: 6),
            "Expected Media Offload screen"
        )
        attachScreenshot(named: "nav-05-media-offload")
        dismissSheetWithDone(in: app, context: "Media Offload")

        // 6. Activity Log
        let activityBtn = activityLogButton(in: app)
        revealCompactUtilityControl(activityBtn, in: app)
        tapControl(activityBtn, description: "Activity Log")
        XCTAssertTrue(
            app.navigationBars["Activity Log"].waitForExistence(timeout: 6),
            "Expected Activity Log screen"
        )
        attachScreenshot(named: "nav-06-activity-log")
        let backToStageCam = app.navigationBars["Activity Log"].buttons.element(boundBy: 0)
        tapControl(backToStageCam, description: "Back from Activity Log")
        XCTAssertTrue(p4pStop.waitForExistence(timeout: 6), "Expected return from Activity Log")

        // 7. Preferences -> Gear Inventory & Catalog -> About StageCam -> What's New
        let prefsBtn = app.buttons["Preferences"]
        revealCompactUtilityControl(prefsBtn, in: app)
        tapControl(prefsBtn, description: "Preferences")
        XCTAssertTrue(
            app.navigationBars["Preferences"].waitForExistence(timeout: 6),
            "Expected Preferences screen"
        )
        attachScreenshot(named: "nav-07-preferences")

        let gearQuery = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Gear Inventory & Catalog'")).firstMatch
        let gearRow = scrollToElement(gearQuery, in: app)
        tapControl(gearRow, description: "Gear Inventory & Catalog")
        XCTAssertTrue(
            app.navigationBars["Gear Inventory"].waitForExistence(timeout: 6),
            "Expected Gear Inventory screen"
        )
        attachScreenshot(named: "nav-08-gear-inventory")
        app.navigationBars["Gear Inventory"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Preferences"].waitForExistence(timeout: 5))

        let aboutQuery = app.buttons.matching(NSPredicate(format: "label CONTAINS 'About StageCam'")).firstMatch
        let aboutRow = scrollToElement(aboutQuery, in: app)
        tapControl(aboutRow, description: "About StageCam")
        XCTAssertTrue(
            app.navigationBars["About StageCam"].waitForExistence(timeout: 6),
            "Expected About StageCam screen"
        )
        attachScreenshot(named: "nav-09-about")

        let whatsNewQuery = app.buttons.matching(NSPredicate(format: "label CONTAINS \"What's New & Change History\"")).firstMatch
        let whatsNewRow = scrollToElement(whatsNewQuery, in: app)
        tapControl(whatsNewRow, description: "What's New & Change History")
        XCTAssertTrue(
            app.navigationBars["What's New"].waitForExistence(timeout: 6),
            "Expected What's New screen"
        )
        attachScreenshot(named: "nav-10-whats-new")

        // Back out to Preferences and close
        app.navigationBars["What's New"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["About StageCam"].waitForExistence(timeout: 5))
        app.navigationBars["About StageCam"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Preferences"].waitForExistence(timeout: 5))
        dismissSheetWithDone(in: app, context: "Preferences")
    }

    private func scrollToElement(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 10
    ) -> XCUIElement {
        if element.exists && element.isHittable {
            return element
        }
        let scrollContainer = app.tables.firstMatch.exists
            ? app.tables.firstMatch
            : (app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch)
        for _ in 0 ..< maxSwipes {
            if element.exists && element.isHittable {
                return element
            }
            if scrollContainer.exists {
                scrollContainer.swipeUp()
            } else {
                app.swipeUp()
            }
        }
        return element
    }
}
