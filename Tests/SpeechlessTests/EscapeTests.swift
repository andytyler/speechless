import XCTest
import Carbon.HIToolbox
import ApplicationServices
@testable import Speechless

final class EscapeTests:XCTestCase {
    func testEscapeRecognisesProvisionalCaptureBeforeDisarming() throws {
        let shortcut=CaptureShortcut()
        var arming=false
        var cancels=0
        shortcut.onArm={ _ in arming=true }
        shortcut.onDisarm={ arming=false }
        shortcut.onEscape={
            guard arming else {return false}
            cancels+=1
            return true
        }
        shortcut.route(.arm,at:1)
        XCTAssertTrue(try escape(shortcut))
        XCTAssertFalse(arming)
        XCTAssertTrue(try escape(shortcut,repeatKey:true))
        XCTAssertTrue(try escape(shortcut,down:false))
        XCTAssertEqual(cancels,1)
        XCTAssertFalse(try escape(shortcut))
    }

    private func escape(_ shortcut:CaptureShortcut, down:Bool=true, repeatKey:Bool=false) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource:nil, virtualKey:CGKeyCode(kVK_Escape), keyDown:down))
        if repeatKey {event.setIntegerValueField(.keyboardEventAutorepeat,value:1)}
        return shortcut.handleEscape(down ? .keyDown:.keyUp,event)
    }
    func testEscapeCancelsHeldAndHandsFreeWithoutFinish() throws {
        for locked in [false,true] {
            let shortcut=CaptureShortcut()
            var capturing=false
            var cancelled=0
            shortcut.onStart={mode in
                XCTAssertEqual(mode,locked)
                capturing=true
                return true
            }
            shortcut.onUp={XCTFail("Cancelled capture must not deliver")}
            shortcut.onEscape={
                guard capturing else{return false}
                capturing=false
                cancelled+=1
                return true
            }
            if locked {
                for t in [0.0,0.18] {
                    shortcut.route(.arm,at:t)
                    shortcut.route(.release,at:t+0.07)
                }
            } else {shortcut.dispatch(.startHeld)}
            XCTAssertTrue(capturing)
            XCTAssertTrue(try escape(shortcut))
            XCTAssertTrue(try escape(shortcut,repeatKey:true))
            XCTAssertTrue(try escape(shortcut,down:false))
            shortcut.route(.release,at:1.3)
            shortcut.dispatch(.endHeld)
            XCTAssertFalse(shortcut.locked)
            XCTAssertFalse(capturing)
            XCTAssertEqual(cancelled,1)
            XCTAssertFalse(try escape(shortcut))
            XCTAssertFalse(try escape(shortcut,down:false))
        }
    }
    func testEscapeDuringRefinementAndBetweenTaps() throws {
        let shortcut=CaptureShortcut()
        var waiting=true
        shortcut.onEscape={let active=waiting;waiting=false;return active}
        shortcut.onStart={_ in XCTFail("Escape should forget the prior tap");return false}
        shortcut.route(.arm,at:0)
        shortcut.route(.release,at:0.08)
        XCTAssertTrue(try escape(shortcut))
        XCTAssertFalse(waiting)
        shortcut.route(.arm,at:0.2)
        shortcut.route(.release,at:0.27)
        XCTAssertFalse(shortcut.locked)
    }
}
