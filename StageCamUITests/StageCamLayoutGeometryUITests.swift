import CoreGraphics
import XCTest

/// Automated layout geometry, single-line text integrity, clipping, overlap, hit-target,
/// Dynamic Type, and accessibility audit assertions across StageCam's live-show states.
@MainActor
final class StageCamLayoutGeometryUITests: StageCamUITestCase {

    // MARK: - 1. Disconnected & Connecting Tiles

    func testDisconnectedAndConnectingTileGeometry() {
        let app = launchApp(scenario: "disconnected")
        let viewport = viewportBounds(in: app)

        let connectP4P = app.buttons["Connect Pocket 4 Pro"]
        XCTAssertTrue(connectP4P.waitForExistence(timeout: 8), "Expected Connect Pocket 4 Pro pill")
        let cancelConnecting = app.buttons["Cancel"]
        XCTAssertTrue(cancelConnecting.waitForExistence(timeout: 8), "Expected Cancel button on connecting Pocket 3 tile")

        attachScreenshot(named: "layout-01-disconnected")

        let connectButtons = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Connect ' AND NOT label BEGINSWITH 'Connect all '")
        ).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(connectButtons.count, 3, "Expected Connect pills on disconnected camera cards")

        var checkedFrames: [NamedFrame] = []
        for button in connectButtons {
            guard button.isHittable else { continue }
            let frame = button.frame
            let label = button.label
            assertWithinViewport(frame: frame, viewport: viewport, description: "Connect pill '\(label)'")
            assertSingleLine(frame: frame, label: label, maxHeight: 54, description: "Connect pill '\(label)'")
            assertMinimumHitTarget(frame: frame, minWidth: 44, minHeight: 44, description: "Connect pill '\(label)'")
            checkedFrames.append(NamedFrame(name: label, frame: frame))
        }

        if cancelConnecting.isHittable {
            let cancelFrame = cancelConnecting.frame
            assertWithinViewport(frame: cancelFrame, viewport: viewport, description: "Connecting Cancel pill")
            assertSingleLine(frame: cancelFrame, label: cancelConnecting.label, maxHeight: 60, description: "Connecting Cancel pill")
            assertMinimumHitTarget(frame: cancelFrame, minWidth: 44, minHeight: 44, description: "Connecting Cancel pill")
            checkedFrames.append(NamedFrame(name: "Cancel", frame: cancelFrame))
        }

        let connectAll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Connect all '")).firstMatch
        if connectAll.exists && connectAll.isHittable {
            let connectAllFrame = connectAll.frame
            let connectAllLabel = connectAll.label
            assertWithinViewport(frame: connectAllFrame, viewport: viewport, description: "Connect All pill")
            assertSingleLine(frame: connectAllFrame, label: connectAllLabel, maxHeight: 46, description: "Connect All pill")
            checkedFrames.append(NamedFrame(name: connectAllLabel, frame: connectAllFrame))
        }

        assertNoSiblingOverlap(checkedFrames, context: "Disconnected Controls controls")
    }

    // MARK: - 2. Connected + Preview Collapsed & Zoom Pills

    func testPreviewCollapsedAndZoomPillGeometry() {
        let app = launchApp(scenario: "preview-collapsed")
        let viewport = viewportBounds(in: app)

        let p4pShutter = app.buttons["Start recording on Pocket 4 Pro"]
        XCTAssertTrue(p4pShutter.waitForExistence(timeout: 8), "Expected Pocket 4 Pro shutter button")

        attachScreenshot(named: "layout-02-preview-collapsed")

        // Preview-first default: collapsed grab tab visible, expanded dismiss button absent.
        let grabTab = app.buttons["camera-info-grab-tab.Pocket 4 Pro"]
        XCTAssertTrue(grabTab.waitForExistence(timeout: 5), "Expected collapsed info grab tab on Pocket 4 Pro")
        XCTAssertFalse(
            app.buttons["camera-info-dismiss.Pocket 4 Pro"].exists,
            "Info overlay should start collapsed in preview-collapsed scenario"
        )

        // Global transport bar: Start All & Stop All must be single-line, unclipped, >= 44 pt tall, non-overlapping.
        let startAll = startAllButton(in: app)
        let stopAll = stopAllButton(in: app)
        XCTAssertTrue(startAll.waitForExistence(timeout: 5), "Expected Start All button")
        XCTAssertTrue(stopAll.waitForExistence(timeout: 5), "Expected Stop All button")
        let startAllFrame = startAll.frame
        let startAllLabel = startAll.label
        let stopAllFrame = stopAll.frame
        let stopAllLabel = stopAll.label
        assertWithinViewport(frame: startAllFrame, viewport: viewport, description: "Start All button")
        assertWithinViewport(frame: stopAllFrame, viewport: viewport, description: "Stop All button")
        assertSingleLine(frame: startAllFrame, label: startAllLabel, maxHeight: 58, description: "Start All button")
        assertSingleLine(frame: stopAllFrame, label: stopAllLabel, maxHeight: 58, description: "Stop All button")
        assertMinimumHitTarget(frame: startAllFrame, minWidth: 44, minHeight: 44, description: "Start All button")
        assertMinimumHitTarget(frame: stopAllFrame, minWidth: 44, minHeight: 44, description: "Stop All button")
        assertNoSiblingOverlap(
            [
                NamedFrame(name: startAllLabel, frame: startAllFrame),
                NamedFrame(name: stopAllLabel, frame: stopAllFrame),
            ],
            context: "Global transport bar"
        )

        // Every visible shutter button meets >= 44x44 pt and never overlaps sibling shutter controls.
        let shutters = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Start recording on ' AND NOT label CONTAINS 'eligible camera'")
        ).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(shutters.count, 2, "Expected connected camera shutter buttons")
        var shutterFrames: [NamedFrame] = []
        for btn in shutters {
            guard btn.isHittable else { continue }
            let frame = btn.frame
            let label = btn.label
            assertWithinViewport(frame: frame, viewport: viewport, description: "Shutter '\(label)'")
            assertMinimumHitTarget(frame: frame, minWidth: 44, minHeight: 44, description: "Shutter '\(label)'")
            shutterFrames.append(NamedFrame(name: label, frame: frame))
        }
        assertNoSiblingOverlap(shutterFrames, context: "Camera shutter buttons")

        // Optical & digital zoom pills on Pocket 4 Pro / Pocket 3: single-line, >= 44x44 pt, no sibling overlap.
        let zoomPills = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'zoom-stop.'")
        ).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(zoomPills.count, 2, "Expected optical/digital zoom pills on zoom-capable cameras")
        var visibleZoomFrames: [NamedFrame] = []
        for pill in zoomPills {
            guard pill.isHittable else { continue }
            let frame = pill.frame
            // Horizontal ScrollView may hold trailing off-screen stops beyond the strip; check visible stops.
            guard frame.minX >= viewport.minX - 1 && frame.maxX <= viewport.maxX + 1 else { continue }
            let id = pill.identifier
            let label = pill.label
            assertWithinViewport(frame: frame, viewport: viewport, description: "Zoom pill '\(id)'")
            assertSingleLine(frame: frame, label: label, maxHeight: 54, description: "Zoom pill '\(id)'")
            assertMinimumHitTarget(frame: frame, minWidth: 44, minHeight: 44, description: "Zoom pill '\(id)'")
            visibleZoomFrames.append(NamedFrame(name: id, frame: frame))
        }
        XCTAssertFalse(visibleZoomFrames.isEmpty, "Expected at least one visible zoom pill inside viewport")
        assertNoSiblingOverlap(visibleZoomFrames, context: "Visible zoom pills")
    }

    // MARK: - 3. Connected + Preview Expanded Info Overlay

    func testPreviewExpandedOverlayGeometry() {
        let app = launchApp(scenario: "preview-expanded")
        let viewport = viewportBounds(in: app)

        let dismissOverlay = app.buttons["camera-info-dismiss.Pocket 4 Pro"]
        XCTAssertTrue(
            dismissOverlay.waitForExistence(timeout: 8),
            "Expected expanded camera info overlay dismiss button on Pocket 4 Pro"
        )

        attachScreenshot(named: "layout-03-preview-expanded")

        let frame = dismissOverlay.frame
        assertWithinViewport(frame: frame, viewport: viewport, description: "Expanded info overlay dismiss button")
        assertMinimumHitTarget(frame: frame, minWidth: 44, minHeight: 44, description: "Expanded info overlay dismiss button")
    }

    // MARK: - 4. Active Multi-Camera Recording & Auditorium Dim Mode

    func testRecordingGeometry() {
        let app = launchApp(scenario: "recording")
        let viewport = viewportBounds(in: app)

        let p4pStop = app.buttons["Stop recording on Pocket 4 Pro"]
        XCTAssertTrue(p4pStop.waitForExistence(timeout: 8), "Expected Pocket 4 Pro Stop shutter in recording scenario")

        attachScreenshot(named: "layout-04-recording")
        verifyRecordingGeometry(in: app, viewport: viewport, context: "Recording (Normal)")
    }

    func testAuditoriumDimModeRecordingGeometry() {
        let dimApp = launchApp(scenario: "recording-dim")
        let dimViewport = viewportBounds(in: dimApp)
        let dimStop = dimApp.buttons["Stop recording on Pocket 4 Pro"]
        XCTAssertTrue(dimStop.waitForExistence(timeout: 8), "Expected Pocket 4 Pro Stop shutter in Auditorium Dim Mode")

        attachScreenshot(named: "layout-05-recording-dim")
        verifyRecordingGeometry(in: dimApp, viewport: dimViewport, context: "Recording (Auditorium Dim Mode)")
    }

    private func verifyRecordingGeometry(
        in app: XCUIApplication,
        viewport: CGRect,
        context: String
    ) {
        let recTimers = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'REC '")
        ).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(recTimers.count, 1, "\(context): expected visible REC MM:SS timers")

        var headerElements: [NamedFrame] = []
        for (idx, timer) in recTimers.enumerated() {
            let frame = timer.frame
            guard !frame.isEmpty && frame.minY >= viewport.minY && frame.maxY <= viewport.maxY else { continue }
            let label = timer.label
            assertWithinViewport(frame: frame, viewport: viewport, description: "\(context) REC timer '\(label)'")
            // Single-line caption2 REC timer is ~14-18 pt tall; > 28 pt catches vertical wrapping (#163).
            assertSingleLine(frame: frame, label: label, maxHeight: 28, description: "\(context) REC timer '\(label)'")
            headerElements.append(NamedFrame(name: "timer-\(idx):\(label)", frame: frame))
        }

        let stopShutters = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Stop recording on ' AND NOT label CONTAINS 'rolling camera'")
        ).allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(stopShutters.count, 1, "\(context): expected active Stop shutter buttons")
        for shutter in stopShutters {
            guard shutter.isHittable else { continue }
            let frame = shutter.frame
            let label = shutter.label
            assertWithinViewport(frame: frame, viewport: viewport, description: "\(context) shutter '\(label)'")
            assertMinimumHitTarget(frame: frame, minWidth: 44, minHeight: 44, description: "\(context) shutter '\(label)'")
            headerElements.append(NamedFrame(name: label, frame: frame))
        }

        assertNoSiblingOverlap(headerElements, context: "\(context) REC timers and shutter controls")

        let stopAll = stopAllButton(in: app)
        XCTAssertTrue(stopAll.exists && stopAll.isEnabled, "\(context): expected Stop All button enabled while recording")
        let stopAllFrame = stopAll.frame
        assertWithinViewport(frame: stopAllFrame, viewport: viewport, description: "\(context) Stop All button")
        assertSingleLine(frame: stopAllFrame, label: stopAll.label, maxHeight: 58, description: "\(context) Stop All button")
        assertMinimumHitTarget(frame: stopAllFrame, minWidth: 44, minHeight: 44, description: "\(context) Stop All button")
    }

    // MARK: - 5. Named Alerts & Charging Borders

    func testAlertsAndChargingGeometry() {
        let app = launchApp(scenario: "alerts-charging")
        let viewport = viewportBounds(in: app)

        let batteryChip = app.buttons["topbar.alert.battery"]
        let storageChip = app.buttons["topbar.alert.storage"]
        XCTAssertTrue(batteryChip.waitForExistence(timeout: 8), "Expected named top-bar battery alert chip")
        XCTAssertTrue(storageChip.waitForExistence(timeout: 8), "Expected named top-bar storage alert chip")

        attachScreenshot(named: "layout-06-alerts-charging")

        let batteryFrame = batteryChip.frame
        let batteryLabel = batteryChip.label
        let storageFrame = storageChip.frame
        let storageLabel = storageChip.label

        assertWithinViewport(frame: batteryFrame, viewport: viewport, description: "Top-bar battery alert chip")
        if !isCompactWidth(in: app) {
            // On compact iPhone widths, alert chips sit inside an explicit horizontal ScrollView
            // so the second named chip may scroll past the trailing edge without clipping its text.
            assertWithinViewport(frame: storageFrame, viewport: viewport, description: "Top-bar storage alert chip")
        }
        assertSingleLine(frame: batteryFrame, label: batteryLabel, maxHeight: 52, description: "Top-bar battery alert chip")
        assertSingleLine(frame: storageFrame, label: storageLabel, maxHeight: 52, description: "Top-bar storage alert chip")
        assertMinimumHitTarget(frame: batteryFrame, minWidth: 44, minHeight: 44, description: "Top-bar battery alert chip")
        assertMinimumHitTarget(frame: storageFrame, minWidth: 44, minHeight: 44, description: "Top-bar storage alert chip")
        assertNoSiblingOverlap(
            [
                NamedFrame(name: "topbar.alert.battery", frame: batteryFrame),
                NamedFrame(name: "topbar.alert.storage", frame: storageFrame),
            ],
            context: "Top-bar alert chips"
        )

        // Charging camera (Pocket 4 Pro) has charging accessibility label and NO alert badge.
        let chargingTitle = app.staticTexts["Pocket 4 Pro, charging"]
        XCTAssertTrue(chargingTitle.waitForExistence(timeout: 5), "Expected Pocket 4 Pro charging state label")
        XCTAssertFalse(
            app.buttons["camera-alert-badge.Pocket 4 Pro"].exists,
            "Healthy charging camera must not display an alert badge"
        )

        // Alert cameras MUST display >= 44x44 pt clickable `!` alert badges without overlapping shutter buttons.
        for camera in ["Pocket 3", "Osmo Nano", "Action 6"] {
            let badge = app.buttons["camera-alert-badge.\(camera)"]
            scrollVerticallyToReveal(badge, in: app)
            XCTAssertTrue(
                badge.waitForExistence(timeout: 5),
                "Expected clickable ! alert badge on \(camera) card"
            )
            XCTAssertTrue(
                badge.isHittable,
                "Expected ! alert badge on \(camera) card to be hittable"
            )
            let badgeFrame = badge.frame
            assertWithinViewport(frame: badgeFrame, viewport: viewport, description: "Alert badge for \(camera)")
            assertMinimumHitTarget(frame: badgeFrame, minWidth: 44, minHeight: 44, description: "Alert badge for \(camera)")
            let shutter = app.buttons["Start recording on \(camera)"]
            XCTAssertTrue(shutter.exists && shutter.isHittable, "Expected shutter button alongside alert badge on \(camera)")
            assertNoSiblingOverlap(
                [
                    NamedFrame(name: "alert-badge-\(camera)", frame: badgeFrame),
                    NamedFrame(name: "shutter-\(camera)", frame: shutter.frame),
                ],
                context: "\(camera) header badge vs shutter"
            )
        }
    }

    // MARK: - 6. Controls List Layout

    func testControlsListLayoutGeometry() {
        let app = launchApp(scenario: "controls-list")
        let viewport = viewportBounds(in: app)

        let p4pShutter = app.buttons["Start recording on Pocket 4 Pro"]
        XCTAssertTrue(p4pShutter.waitForExistence(timeout: 8), "Expected Pocket 4 Pro in Controls List layout")

        attachScreenshot(named: "layout-07-controls-list")

        let shutterFrame = p4pShutter.frame
        assertWithinViewport(frame: shutterFrame, viewport: viewport, description: "List layout Pocket 4 Pro shutter")
        assertMinimumHitTarget(frame: shutterFrame, minWidth: 44, minHeight: 44, description: "List layout Pocket 4 Pro shutter")

        let startAll = startAllButton(in: app)
        XCTAssertTrue(startAll.exists && startAll.isHittable, "Expected Start All button in List layout")
        let startAllFrame = startAll.frame
        assertWithinViewport(frame: startAllFrame, viewport: viewport, description: "List layout Start All button")
        assertSingleLine(frame: startAllFrame, label: startAll.label, maxHeight: 58, description: "List layout Start All button")
    }

    // MARK: - 7. Dynamic Type Stress Pass (AccessibilityL)

    func testDynamicTypeAccessibilityLStressPass() {
        let app = launchApp(
            scenario: "recording",
            extraArguments: [
                "-UIPreferredContentSizeCategoryName",
                "UICTContentSizeCategoryAccessibilityL",
            ]
        )
        let viewport = viewportBounds(in: app)

        let p4pStop = app.buttons["Stop recording on Pocket 4 Pro"]
        XCTAssertTrue(
            p4pStop.waitForExistence(timeout: 8),
            "Expected Pocket 4 Pro Stop shutter at AccessibilityL Dynamic Type"
        )

        attachScreenshot(named: "layout-08-dynamic-type-axl")

        let p4pStopFrame = p4pStop.frame
        assertWithinViewport(frame: p4pStopFrame, viewport: viewport, description: "AXL Pocket 4 Pro Stop shutter")
        assertMinimumHitTarget(frame: p4pStopFrame, minWidth: 44, minHeight: 44, description: "AXL Pocket 4 Pro Stop shutter")
        XCTAssertTrue(p4pStop.isHittable, "Expected Pocket 4 Pro Stop shutter to remain hittable at AXL")

        let stopAll = stopAllButton(in: app)
        XCTAssertTrue(stopAll.waitForExistence(timeout: 5), "Expected Stop All button at AXL")
        let stopAllFrame = stopAll.frame
        assertWithinViewport(frame: stopAllFrame, viewport: viewport, description: "AXL Stop All button")
        assertMinimumHitTarget(frame: stopAllFrame, minWidth: 44, minHeight: 44, description: "AXL Stop All button")
        XCTAssertTrue(stopAll.isHittable, "Expected Stop All button to remain hittable at AXL")

        let prefs = app.buttons["Preferences"]
        if isCompactWidth(in: app) {
            // On compact iPhone at AccessibilityL, Preferences sits at the trailing end of the scrollable
            // compact utility bar; verify it exists and that top-bar Add Camera stays immediately hittable.
            XCTAssertTrue(prefs.exists, "Expected Preferences button in compact utility bar at AXL")
            let addCamera = app.buttons["Add Camera"]
            XCTAssertTrue(addCamera.exists && addCamera.isHittable, "Expected Add Camera toolbar button to remain hittable at AXL")
        } else {
            XCTAssertTrue(prefs.exists && prefs.isHittable, "Expected Preferences button to remain hittable at AXL")
        }
    }

    // MARK: - 8. Woodstock Mosaic Pure-Video & HUD Geometry

    func testWoodstockMosaicGeometry() {
        let app = launchApp(scenario: "woodstock")
        let viewport = viewportBounds(in: app)

        // Wait for Woodstock panes to render, then capture pure-video chrome-free screenshot.
        let pane = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Pocket 4 Pro'")).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 8), "Expected Woodstock Mosaic camera pane for Pocket 4 Pro")
        attachScreenshot(named: "layout-09-woodstock-mosaic")

        // Tap screen to reveal floating HUD and verify Controls exit button geometry.
        let controlsBtn = app.buttons["Controls"].firstMatch
        for _ in 0 ..< 2 where !(controlsBtn.exists && controlsBtn.isHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = controlsBtn.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(controlsBtn.exists && controlsBtn.isHittable, "Expected hittable Controls button in Woodstock HUD")
        var controlsFrame = controlsBtn.frame
        if controlsFrame.isEmpty || controlsFrame.isNull {
            // Re-tap once if the HUD auto-hide timer dismissed between waitForExistence and frame query.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(controlsBtn.waitForExistence(timeout: 5), "Expected Controls button after HUD re-reveal")
            controlsFrame = controlsBtn.frame
        }
        assertWithinViewport(frame: controlsFrame, viewport: viewport, description: "Woodstock HUD Controls button")
        assertMinimumHitTarget(frame: controlsFrame, minWidth: 44, minHeight: 44, description: "Woodstock HUD Controls button")
        attachScreenshot(named: "layout-10-woodstock-hud")
    }

    // MARK: - 9. System Accessibility Audit

    func testAccessibilityAuditOnPrimaryControls() throws {
        let app = launchApp(scenario: "preview-collapsed")
        let p4pShutter = app.buttons["Start recording on Pocket 4 Pro"]
        XCTAssertTrue(p4pShutter.waitForExistence(timeout: 8))

        // Audit interactive descriptions, >= 44 pt hit regions, and accessibility traits.
        // Omit `.elementDetection` (Vision OCR false-positives on intentional `.accessibilityHidden(true)`
        // decorative badges like "DJI" / "DIG" with `element == nil` on Xcode 26.6) and `.textClipped`
        // (flags intentional `.lineLimit(1)` single-line titles; Dynamic Type stress is verified
        // directly in `testDynamicTypeAccessibilityLStressPass`).
        let auditTypes: XCUIAccessibilityAuditType = [
            .sufficientElementDescription,
            .hitRegion,
            .trait,
        ]
        try app.performAccessibilityAudit(for: auditTypes) { issue in
            guard let element = issue.element else {
                NSLog("[UIQA-A11yAudit] Unfiltered issue (no element): type=%@ compact=%@ detail=%@",
                      String(describing: issue.auditType),
                      issue.compactDescription,
                      issue.detailedDescription)
                return false
            }
            // Ignore system status bar and UIKit navigation bar chrome outside app control.
            if element.elementType == .statusBar || element.elementType == .navigationBar {
                return true
            }
            if issue.auditType == .sufficientElementDescription && element.elementType == .staticText {
                // Apple's audit flags dotted IPv4 addresses (e.g. "192.168.8.175") as non-human-readable identifiers.
                let label = element.label
                if label.split(separator: ".").count == 4 && label.allSatisfy({ $0.isNumber || $0 == "." }) {
                    return true
                }
            }
            if issue.auditType == .hitRegion {
                // Ignore non-interactive SwiftUI ProgressView spinners and static labels.
                if element.elementType == .activityIndicator || element.elementType == .staticText {
                    return true
                }
            }
            NSLog("[UIQA-A11yAudit] Unfiltered issue: type=%@ compact=%@ detail=%@ element=%@",
                  String(describing: issue.auditType),
                  issue.compactDescription,
                  issue.detailedDescription,
                  element.debugDescription)
            return false
        }
    }
}
