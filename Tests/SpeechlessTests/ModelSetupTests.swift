import AVFoundation
import XCTest
@testable import Speechless

final class ModelSetupTests: XCTestCase {
    private let suite = "dev.ajt.speechless.test." + UUID().uuidString
    private var prefs: UserDefaults { UserDefaults(suiteName: suite)! }
    override func tearDown() {
        prefs.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testAutomaticPunctuationDefaultsOnAndPersistsBothWays() {
        let first = prefs
        XCTAssertTrue(first.automaticPunctuation)
        first.automaticPunctuation.toggle()
        XCTAssertFalse(prefs.automaticPunctuation)
        prefs.automaticPunctuation.toggle()
        XCTAssertTrue(first.automaticPunctuation)
    }

    func testUpgradeKeepsExplicitOptOutAndOtherPreferences() {
        prefs.set(false, forKey: "automaticPunctuation")
        prefs.set(true, forKey: "practiceIntroduced")
        XCTAssertFalse(prefs.automaticPunctuation)
        prefs.automaticPunctuation = true
        XCTAssertTrue(prefs.bool(forKey: "automaticPunctuation"))
        XCTAssertTrue(prefs.bool(forKey: "practiceIntroduced"))
    }

    func testSettingsLinksFollowTheVisiblePermissionStep() {
        XCTAssertEqual(SetupAccess.Step.accessibility.settingsURL?.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        XCTAssertEqual(SetupAccess.Step.inputMonitoring.settingsURL?.query, "Privacy_ListenEvent")
        XCTAssertEqual(SetupAccess.Step.camera.settingsURL?.query, "Privacy_Camera")
        XCTAssertNil(SetupAccess.Step.ready.settingsURL)
        XCTAssertNil(SetupAccess.Step.reconnect.settingsURL)
    }

    func testPermissionActionOnlyRequestsTheNextMissingPermission() {
        XCTAssertEqual(SetupAccess(needsAccessibility: true, camera: .notDetermined).action, "Open Accessibility Settings")
        XCTAssertEqual(SetupAccess(needsAccessibility: true, camera: .authorized).action, "Open Accessibility Settings")
        XCTAssertEqual(SetupAccess(needsAccessibility: false, camera: .notDetermined).action, "Allow camera access")
        XCTAssertEqual(SetupAccess(needsAccessibility: false, camera: .denied).action, "Open camera settings")
        XCTAssertEqual(SetupAccess(needsAccessibility: false, camera: .authorized).step, .ready)
    }

    func testAccessibilityThenShortcutThenCameraGuidance() {
        for camera in [AVAuthorizationStatus.notDetermined, .denied, .authorized] {
            let first = SetupAccess(needsAccessibility: true, camera: camera,
                                    needsInputMonitoring: true, needsShortcutRetry: true)
            XCTAssertEqual(first.pane, "Accessibility")
            let input = SetupAccess(needsAccessibility: false, camera: camera,
                                    needsInputMonitoring: true, needsShortcutRetry: true)
            XCTAssertEqual(input.pane, "Input Monitoring")
            XCTAssertEqual(input.action, "Open Input Monitoring Settings")
            let shortcut = SetupAccess(needsAccessibility: false, camera: camera, needsShortcutRetry: true)
            XCTAssertNil(shortcut.pane)
            XCTAssertEqual(shortcut.action, "Check Right Option")
            let last = SetupAccess(needsAccessibility: false, camera: camera)
            XCTAssertNil(last.pane)
            XCTAssertEqual(last.step, camera == .authorized ? .ready : .camera)
        }
    }
}
