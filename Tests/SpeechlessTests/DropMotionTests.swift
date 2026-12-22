import XCTest
@testable import Speechless

final class DropMotionTests: XCTestCase {
    func testWaitingStagesShareOnePullAndNeverReleaseOnATimer() {
        var motion = DropMotion()
        motion.setCue(.warming, at:0)
        var depths = [Double]()
        for i in 0...480 {
            let time = Double(i) / 60
            var uninterrupted = motion
            if i == 12 { motion.setCue(.starting, at:time) }
            if i == 22 { motion.setCue(.finding, at:time) }
            if i == 45 { motion.setCue(.position, at:time) }
            motion.advance(at:time, dt:1/60, extending:true, handsFree:true, reduce:false)
            uninterrupted.advance(at:time, dt:1/60, extending:true, handsFree:true, reduce:false)
            XCTAssertEqual(motion.progress, uninterrupted.progress)
            XCTAssertTrue((0.1...0.44).contains(motion.progress))
            XCTAssertEqual(motion.glint(at:time), 0)
            XCTAssertEqual(motion.split, 0)
            depths.append(motion.progress)
        }
        XCTAssertLessThan(depths[0], depths[30])
        XCTAssertGreaterThan(depths[30], depths[65])
        XCTAssertLessThan(depths[65], depths[100])
    }

    func testFlashIsBoundToFirstRecordingCueAndExpiresInRealTime() {
        var motion = DropMotion()
        motion.setCue(.starting, at:1)
        motion.setCue(.recording, at:1.07)
        motion.setCue(.recording, at:1.11)
        XCTAssertEqual(motion.glint(at:1.16), 0.25, accuracy:0.0001)
        XCTAssertEqual(motion.glint(at:1.5), 0)
        for i in 1...60 {
            motion.advance(at:1.07+Double(i)/60, dt:1/60, extending:true, handsFree:true, reduce:false)
        }
        XCTAssertEqual(motion.progress, 1)
        XCTAssertEqual(motion.split, 1)
        motion.setCue(.finding, at:2.1)
        motion.setCue(.recording, at:2.3)
        XCTAssertEqual(motion.glint(at:2.36), 0)
        motion.setCue(nil, at:2.4)
        motion.setCue(.starting, at:2.42)
        motion.setCue(.recording, at:2.46)
        XCTAssertGreaterThan(motion.glint(at:2.5), 0)
    }

    func testInterruptedFlashNeverBleedsIntoRetryOrDismissal() {
        var motion = DropMotion()
        motion.setCue(.recording, at:0)
        XCTAssertGreaterThan(motion.glint(at:0.02), 0)
        motion.setCue(.position, at:0.03)
        motion.setCue(.recording, at:0.05)
        XCTAssertEqual(motion.glint(at:0.06), 0)
        motion.setCue(nil, at:0.07)
        motion.setCue(.starting, at:0.08)
        motion.advance(at:0.10, dt:0.02, extending:true, handsFree:false, reduce:false)
        motion.setCue(nil, at:0.11)
        for i in 1...30 {
            let time = 0.11+Double(i)/60
            motion.advance(at:time, dt:1/60, extending:false, handsFree:false, reduce:false)
            XCTAssertEqual(motion.glint(at:time), 0)
        }
        XCTAssertEqual(motion.progress, 0)
    }

    func testReduceMotionProvidesTwoStationaryStates() {
        var motion = DropMotion()
        motion.setCue(.starting, at:0)
        motion.advance(at:0.01, dt:1/60, extending:true, handsFree:false, reduce:true)
        let depth = motion.progress
        motion.advance(at:2.5, dt:1/60, extending:true, handsFree:false, reduce:true)
        XCTAssertEqual(motion.progress,depth)
        motion.setCue(.recording, at:2.7)
        motion.advance(at:2.8, dt:1/60, extending:true, handsFree:false, reduce:true)
        XCTAssertGreaterThan(motion.progress,depth)
        XCTAssertEqual(motion.split,0)
    }
}
