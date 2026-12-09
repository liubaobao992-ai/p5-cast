import XCTest
@testable import VeyraCore

final class FirstCopyTests: XCTestCase {
    func testPersistentNewThenRepeatedPicksFirstOnly() {
        var p = FirstCopyPhase()
        for i in 1...21 {
            let odd = i % 2 == 1
            if i <= 6 { XCTAssertFalse(p.prefers(i)) }
            else { XCTAssertEqual(p.prefers(i),odd) }
            p.record(index: i, changed: odd ? 80 : 0)
        }
    }
    func testNoiseStillAndNative60NeverForceCorrection() {
        for signals in [[0],[4, 0],[0, 4, 7], [250], [44, 9], [24, 0, 0, 45, 0, 0]] {
            var p = FirstCopyPhase()
            for i in 1...240 {
                p.record(index: i, changed: signals[i % signals.count])
                XCTAssertFalse(p.prefers(i+1))
            }
        }
    }
    func testGapOrConflictingPhaseRequiresConfirmationAgain() {
        var p = FirstCopyPhase()
        for i in 1...6 { p.record(index: i, changed: i%2==1 ? 120 : 0) }
        XCTAssertTrue(p.prefers(7))
        XCTAssertFalse(p.prefers(21))
        p.record(index: 8, changed: 99)
        XCTAssertFalse(p.prefers(9))
        for i in 9...13 { p.record(index: i, changed: i%2==0 ? 90 : 0) }
        XCTAssertTrue(p.prefers(14))
        p.record(index: 14, changed: 0)
        p.record(index: 15, changed: 60)
        XCTAssertFalse(p.prefers(16))
        XCTAssertFalse(p.prefers(17))
    }
}

extension FirstCopyTests {
    func testMotionCanReturnAfterAStationaryMenu() {
        var phase = FirstCopyPhase()
        for n in 1...120 { phase.record(index: n, changed: 0) }
        for n in 121...126 { phase.record(index: n, changed: n % 2 == 1 ? 32 : 0) }
        XCTAssertTrue(phase.prefers(127))
    }
}
