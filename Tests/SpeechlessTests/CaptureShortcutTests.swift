import XCTest
@testable import Speechless

final class CaptureShortcutTests:XCTestCase {
    func testHandsFreeThroughInterruptionsAndSingleFinish() {
        let shortcut=CaptureShortcut()
        var actions=[String]()
        shortcut.onStart={locked in actions.append(locked ? "hands-free":"hold");return true}
        shortcut.onCancel={actions.append("cancel")}
        shortcut.onUp={actions.append("finish")}
        func tap(_ at:Double) {
            shortcut.route(.arm,at:at)
            shortcut.route(.release,at:at+0.06)
        }
        tap(0.0)
        XCTAssertTrue(actions.isEmpty)
        tap(0.20)
        XCTAssertTrue(shortcut.locked)
        shortcut.route(.cancel,at:1)
        shortcut.route(.arm,at:2)
        shortcut.route(.cancel,at:2.03)
        shortcut.route(.release,at:2.05)
        XCTAssertEqual(actions,["hands-free"])
        XCTAssertTrue(shortcut.locked)
        tap(182)
        shortcut.route(.release,at:182.1)
        XCTAssertFalse(shortcut.locked)
        XCTAssertEqual(actions,["hands-free","finish"])
    }

    func testRejectedStartAndManualCancelDoNotLeaveItLocked() {
        let shortcut=CaptureShortcut()
        var accepted=false
        shortcut.onStart={_ in accepted}
        shortcut.onUp={XCTFail("unexpected finish")}
        for start in [0.0,1.0,2.0] {
            shortcut.route(.arm,at:start)
            shortcut.route(.release,at:start+0.06)
            shortcut.route(.arm,at:start+0.20)
            shortcut.route(.release,at:start+0.26)
            XCTAssertEqual(shortcut.locked,accepted)
            accepted=true
            shortcut.clearSession()
            XCTAssertFalse(shortcut.locked)
        }
    }
}
