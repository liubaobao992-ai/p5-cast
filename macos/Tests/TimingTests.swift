import XCTest
@testable import VeyraCore

final class TimingTests: XCTestCase {
    func testHalfRateOnlyWhenRequestedOnSixtyHz() {
        for fps in [59.94, 60.0, 30.0, 24.0] {
            for half in [true, false] {
                let clock = Cadence()
                let accepted = (0..<120).filter {
                    clock.accept(Double($0) / fps, fps: fps, halfRate: half)
                }
                XCTAssertEqual(accepted.count, half && fps > 59 ? 60 : 120)
                XCTAssertEqual(accepted.first, 0)
            }
        }
    }
    func testTimeDiscontinuities() {
        XCTAssertTrue(Cadence.canInterpolate(1, 1.033, fps: 30))
        XCTAssertFalse(Cadence.canInterpolate(1, 1, fps: 30))
        XCTAssertFalse(Cadence.canInterpolate(1, 0.99, fps: 30))
        XCTAssertFalse(Cadence.canInterpolate(1, 1.35, fps: 30))
        XCTAssertFalse(Cadence.canInterpolate(1, .nan, fps: 30))
        XCTAssertFalse(Cadence.canInterpolate(1, 1.067, fps: 30))
    }
    func testQueueIsBoundedAndSwitchedFramesAreRejected() {
        let q = PreviewQueue<Int>(capacity: 3)
        let old = q.generation
        for i in 0...6 { q.push(i, generation: old) }
        XCTAssertEqual(q.dropped, 4)
        XCTAssertEqual(q.pop(), 4)
        let current = q.reset()
        XCTAssertFalse(q.push(7, generation: old))
        XCTAssertNil(q.pop())
        XCTAssertTrue(q.push(8, generation: current))
        XCTAssertEqual(q.pop(), 8)
        XCTAssertEqual(q.dropped, 0)
    }
    func testCompletionsExpireInsteadOfReportingTargetRate() {
        let rate = EventRate()
        rate.reset(at: 10)
        for i in 1...30 { rate.mark(at: 10 + Double(i) / 30) }
        XCTAssertEqual(rate.value(at: 11), 30)
        XCTAssertEqual(rate.value(at: 12.5), 0)
        rate.reset(at: 13)
        XCTAssertEqual(rate.value(at: 14), 0)
    }
}

extension TimingTests {
    func testPacingOnHighRefreshAndMirrors() {
        XCTAssertEqual(DisplayTiming.refresh(system: 120, mirrors: [60,120]), 60)
        XCTAssertEqual(DisplayTiming.refresh(system: 120, mirrors: []), 120)
        XCTAssertEqual(DisplayTiming.drawRate(hz: 120, source: 30, doubling: true), 60)
        XCTAssertEqual(DisplayTiming.drawRate(hz: 120, source: 60, doubling: true), 120)
        XCTAssertEqual(DisplayTiming.drawRate(hz: 60, source: 24, doubling: true), 60)
        XCTAssertEqual(DisplayTiming.drawRate(hz: 60, source: 59.94, doubling: false), 60)
    }
}

extension TimingTests {
    func testLivePairDropsOnlyAWholeStalePair() {
        let q = PreviewQueue<Int>(capacity: 4)
        let id = q.generation
        for i in 0...3 { q.push(i, generation: id) }
        XCTAssertEqual(q.pop(livePair: true), 2)
        XCTAssertEqual(q.dropped, 2)
        q.push(4, generation: id)
        q.push(5, generation: id)
        // A pending original and the following pair fit within one interval of jitter.
        XCTAssertEqual(q.pop(livePair: true), 3)
        XCTAssertEqual(q.pop(livePair: true), 4)
        XCTAssertEqual(q.pop(livePair: true), 5)
        XCTAssertNil(q.pop(livePair: true))
        for i in 0...3 { q.push(i, generation: id) }
        XCTAssertEqual(q.pop(), 0)
    }
}

extension TimingTests {
    func testLowLatencyPresentationIsLimitedToLiveSixtyHzPairs() {
        XCTAssertTrue(DisplayTiming.lowDelay(live: true, rate: 29.97, doubling: true, hz: 59.94))
        XCTAssertTrue(DisplayTiming.lowDelay(live: true, rate: 30, doubling: true, hz: 60))
        XCTAssertFalse(DisplayTiming.lowDelay(live: false, rate: 30, doubling: true, hz: 60))
        XCTAssertFalse(DisplayTiming.lowDelay(live: true, rate: 60, doubling: false, hz: 60))
        XCTAssertFalse(DisplayTiming.lowDelay(live: true, rate: 30, doubling: true, hz: 120))
    }
}
