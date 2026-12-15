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
    func testLiveSingleDropsStaleFramesImmediately() {
        let q = PreviewQueue<Int>(capacity: 4)
        let id = q.generation
        q.push(10, generation: id)
        q.push(11, generation: id)
        q.push(12, generation: id)
        XCTAssertEqual(q.pop(liveSingle: true), 12)
        XCTAssertEqual(q.dropped, 2)
        XCTAssertNil(q.pop(liveSingle: true))
    }
}

extension TimingTests {
    func testLowLatencyPresentationSupportsSixtyAndOneTwentyHzPairs() {
        XCTAssertTrue(DisplayTiming.lowDelay(live: true, rate: 29.97, doubling: true, hz: 59.94))
        XCTAssertTrue(DisplayTiming.lowDelay(live: true, rate: 30, doubling: true, hz: 60))
        XCTAssertTrue(DisplayTiming.lowDelay(live: true, rate: 30, doubling: true, hz: 119.88))
        XCTAssertTrue(DisplayTiming.lowDelay(live: true, rate: 30, doubling: true, hz: 120))
        XCTAssertFalse(DisplayTiming.lowDelay(live: true, rate: 30, doubling: true, hz: 100))
        XCTAssertFalse(DisplayTiming.lowDelay(live: false, rate: 30, doubling: true, hz: 60))
        XCTAssertFalse(DisplayTiming.lowDelay(live: true, rate: 60, doubling: false, hz: 60))
        XCTAssertTrue(DisplayTiming.directLive(live: true, rate: 60, doubling: false, hz: 60))
        XCTAssertTrue(DisplayTiming.directLive(live: true, rate: 60, doubling: false, hz: 120))
        XCTAssertTrue(DisplayTiming.directLive(live: true, rate: 30, doubling: true, hz: 60))
        XCTAssertFalse(DisplayTiming.directLive(live: false, rate: 60, doubling: false, hz: 60))
    }

    func testMinimumPresentationDurationOnlyPacesOneTwentyHzLivePairs() throws {
        XCTAssertNil(DisplayTiming.minimumPresentationDuration(live: true, rate: 30, doubling: true, hz: 60))
        XCTAssertNil(DisplayTiming.minimumPresentationDuration(live: true, rate: 30, doubling: true, hz: 100))
        let ntsc = try XCTUnwrap(DisplayTiming.minimumPresentationDuration(live: true, rate: 29.97, doubling: true, hz: 119.88))
        let exact = try XCTUnwrap(DisplayTiming.minimumPresentationDuration(live: true, rate: 30, doubling: true, hz: 120))
        XCTAssertEqual(ntsc, 1.0 / (29.97 * 2.0) - 0.002, accuracy: 0.0000001)
        XCTAssertEqual(exact, 1.0 / 60.0 - 0.002, accuracy: 0.0000001)
        XCTAssertTrue((0.014...0.015).contains(exact))
    }
}

extension TimingTests {
    func testTransportClockDriftDoesNotFlipTheSelectedHalfOfAPair() {
        // A device may advertise 60.00024 but actually deliver 60000/1001.
        // Native USB PTS carry sub-millisecond jitter and must not be rewritten.
        for rate in [60000.0/1001, 60.0, 60.04] {
            let cadence = Cadence()
            let selected = (0..<5400).filter { index in
                let jitter = sin(Double(index) * 0.83) * 0.00055
                return cadence.accept(1000 + Double(index)/rate + jitter, fps: 60.00024, halfRate: true)
            }
            let bad = zip(selected, selected.dropFirst()).filter { $1 - $0 != 2 }
            XCTAssertEqual(bad.count, 0, "irregular samples at \(rate) Hz")
            XCTAssertEqual(selected.count, 2700)
        }
    }
    func testHalfRateAccountsForMissingDuplicateAndRestartedTimestamps() {
        let clock = Cadence()
        let seen = [0, 0, 2, 3, 4, 5, 7, 8, 9, 101, 102, 103, 1, 2, 3]
        let kept = seen.filter { clock.accept(Double($0) / 60, fps: 60, halfRate: true) }
        XCTAssertEqual(kept, [0, 2, 4, 7, 9, 101, 103, 1, 3])
    }
}
