import XCTest
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hidsystem
@testable import Speechless

final class RightOptionTests: XCTestCase {
    private let right=CGEventFlags(rawValue:UInt64(NX_DEVICERALTKEYMASK)).union(.maskAlternate)
    private let left=CGEventFlags(rawValue:UInt64(NX_DEVICELALTKEYMASK)).union(.maskAlternate)

    func testRightOnlyAndOneRelease() {
        var g=RightOptionGesture()
        XCTAssertEqual(g.flagsChanged(key:kVK_Option,flags:left),.none)
        XCTAssertEqual(g.flagsChanged(key:kVK_Option,flags:[]),.none)
        for flags in [right,.maskAlternate] {
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:flags),.arm)
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:flags),.none)
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:[]),.release)
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:[]),.none)
        }
    }

    func testShortcutOrMouseInterruptNeverPastes() {
        var g=RightOptionGesture()
        for modifier:CGEventFlags in [.maskCommand,.maskShift,.maskControl,.maskSecondaryFn,left] {
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:right.union(modifier)),.none)
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:modifier),.none)
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:right),.arm)
            XCTAssertEqual(g.flagsChanged(key:kVK_Shift,flags:right.union(modifier)),.cancel)
            XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:[]),.none)
        }
        XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:right),.arm)
        XCTAssertEqual(g.interrupt(),.cancel)
        XCTAssertEqual(g.interrupt(),.none)
        XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:[]),.none)
    }

    func testRecoveredAfterLostRelease() {
        var g=RightOptionGesture()
        XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:right),.arm)
        XCTAssertEqual(g.flagsChanged(key:kVK_Command,flags:.maskCommand),.cancel)
        XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:right),.arm)
        XCTAssertEqual(g.flagsChanged(key:kVK_RightOption,flags:[]),.release)
    }
}
