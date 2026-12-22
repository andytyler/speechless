import AVFoundation
import XCTest
@testable import Speechless

private final class TestLibrary: ModelLibrary {
    var installed = Set<ModelGroup>()
    var requests = [Set<ModelGroup>]()
    var offline = false
    func size(_ group: ModelGroup) -> Int64 { 123 }
    func missing(_ group: ModelGroup) -> Int64 { installed.contains(group) ? 0 : size(group) }
    func download(_ groups: Set<ModelGroup>, progress: @escaping (Int64) -> Void) async throws {
        let requested = groups.subtracting(installed)
        requests.append(requested)
        if offline { throw URLError(.notConnectedToInternet) }
        installed.formUnion(requested)
        progress(Int64(requested.count) * 123)
    }
}

final class ModelSetupTests: XCTestCase {
    private let suite = "dev.ajt.speechless.test." + UUID().uuidString
    private var prefs: UserDefaults { UserDefaults(suiteName: suite)! }
    override func tearDown() {
        prefs.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    @MainActor private func settle(_ setup: ModelSetup) async throws {
        for _ in 0..<100 where setup.downloading { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertFalse(setup.downloading)
    }

    @MainActor func testFirstLaunchAndRestartKeepUserChoicesEvenWithAllFilesPresent() async throws {
        let storage = TestLibrary()
        let setup = ModelSetup(files: storage, prefs: prefs)
        XCTAssertTrue(setup.needsSetup)
        XCTAssertTrue(setup.offersWelcome)
        XCTAssertEqual(setup.downloadAction, "Download models from HF")
        XCTAssertFalse(setup.ready)
        setup.show()
        XCTAssertEqual(setup.selected, Set(ModelGroup.allCases))
        XCTAssertEqual(setup.total, 492)
        XCTAssertTrue(storage.requests.isEmpty)
        setup.select(.tracking, false)
        setup.select(.reader, false)
        setup.select(.flare, false)
        XCTAssertTrue(setup.hint.contains("FLARE"))
        setup.select(.punctuation, false)
        XCTAssertEqual(setup.total, 246)
        setup.apply()
        try await settle(setup)
        XCTAssertEqual(storage.requests, [[.reader, .tracking]])
        XCTAssertTrue(setup.ready)
        XCTAssertFalse(setup.offersWelcome)
        XCTAssertFalse(setup.showing)
        XCTAssertFalse(setup.usePunctuation)
        XCTAssertFalse(setup.useFlare)
        storage.installed.formUnion([.flare, .punctuation])
        let reopened = ModelSetup(files: storage, prefs: prefs)
        XCTAssertFalse(reopened.needsSetup)
        XCTAssertFalse(reopened.usePunctuation)
        XCTAssertFalse(reopened.useFlare)
        reopened.show()
        XCTAssertEqual(reopened.selected, [.reader, .tracking])
        reopened.select(.flare, true)
        reopened.apply()
        XCTAssertTrue(reopened.useFlare)
        XCTAssertFalse(reopened.usePunctuation)
        XCTAssertEqual(storage.requests.count, 1)
    }

    @MainActor func testEnableMissingPunctuatorRequiresActionRetryAndRestoresOnRestart() async throws {
        let files = TestLibrary()
        files.installed = [.tracking, .reader, .flare]
        let setup = ModelSetup(files: files, prefs: prefs)
        XCTAssertTrue(setup.setPunctuation(false))
        XCTAssertFalse(setup.offersWelcome)
        XCTAssertFalse(setup.needsSetup)
        XCTAssertFalse(setup.setPunctuation(true))
        XCTAssertTrue(files.requests.isEmpty)
        setup.show(enablePunctuation: true)
        XCTAssertEqual(setup.total, 123)
        setup.dismiss()
        XCTAssertFalse(setup.usePunctuation)
        setup.show(enablePunctuation: true)
        files.offline = true
        setup.apply()
        try await settle(setup)
        XCTAssertTrue(setup.error.contains("internet connection"))
        XCTAssertEqual(setup.downloadAction, "Retry")
        XCTAssertFalse(setup.usePunctuation)
        XCTAssertTrue(setup.showing)
        files.offline = false
        setup.apply()
        try await settle(setup)
        XCTAssertTrue(setup.usePunctuation)
        XCTAssertEqual(files.requests, [[.punctuation], [.punctuation]])
        let nextLaunch = ModelSetup(files: files, prefs: prefs)
        XCTAssertFalse(nextLaunch.needsSetup)
        XCTAssertTrue(nextLaunch.usePunctuation)
        XCTAssertTrue(nextLaunch.setPunctuation(false))
        XCTAssertFalse(ModelSetup(files: files, prefs: prefs).usePunctuation)
        XCTAssertTrue(nextLaunch.setPunctuation(true))
        XCTAssertTrue(ModelSetup(files: files, prefs: prefs).usePunctuation)
        XCTAssertEqual(files.requests.count, 2)
    }

    @MainActor func testPreinstalledModelsNeedNoSetupAndDefaultToEnabled() {
        let files = TestLibrary()
        files.installed = Set(ModelGroup.allCases)
        let setup = ModelSetup(files: files, prefs: prefs)
        XCTAssertTrue(setup.usePunctuation)
        XCTAssertTrue(setup.useFlare)
        XCTAssertFalse(setup.needsSetup)
        setup.show()
        setup.select(.punctuation, false)
        XCTAssertFalse(setup.hint.isEmpty)
        setup.dismiss()
        XCTAssertTrue(setup.usePunctuation)
        XCTAssertTrue(files.requests.isEmpty)
    }

    @MainActor func testOnlyMissingGoogleTrackerAndReturningUser() async throws {
        let files = TestLibrary()
        files.installed = [.reader, .flare, .punctuation]
        prefs.set(true, forKey: "practiceIntroduced")
        let setup = ModelSetup(files: files, prefs: prefs)
        setup.show()
        XCTAssertTrue(setup.needsSetup)
        XCTAssertFalse(setup.offersWelcome)
        XCTAssertEqual(setup.downloadAction, "Download tracker from Google")
        XCTAssertTrue(files.requests.isEmpty)
        setup.apply()
        try await settle(setup)
        XCTAssertEqual(files.requests, [[.tracking]])
        XCTAssertEqual(setup.downloadAction, "Continue")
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
