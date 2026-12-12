import XCTest
@testable import VeyraCore

final class LatencyTests: XCTestCase {
    func testOriginalUsesOwnTimestampAndNotTheSubmission() throws {
        let s = FrameStamp(pts: 100, arrival: 100.012)
        let v = try XCTUnwrap(s.finish(began: 100.013, ready: 100.021, draw: 100.039, sent: 100.040, shown: 100.067))
        XCTAssertEqual(v[0],67,accuracy:0.0001)
        XCTAssertEqual(v[1],55,accuracy:0.0001)
        XCTAssertEqual(v[2],12,accuracy:0.0001)
        XCTAssertEqual(v[3],0,accuracy:0.0001)
        XCTAssertEqual(v[4],1,accuracy:0.0001)
        XCTAssertEqual(v[5],8,accuracy:0.0001)
        XCTAssertEqual(v[6],18,accuracy:0.0001)
        XCTAssertEqual(v[7],1,accuracy:0.0001)
        XCTAssertEqual(v[8],27,accuracy:0.0001)
        XCTAssertEqual(v.dropFirst(2).reduce(0,+),v[0],accuracy:0.0001)
    }
    func testGeneratedUsesMidpointButTracksLatestRequiredSourceArrival() throws {
        let a = FrameStamp(pts: 10, arrival: 10.009)
        let b = FrameStamp(pts: 10.034, arrival: 10.044)
        let v = try XCTUnwrap(b.midpoint(after: a).finish(began: 10.045, ready: 10.05, draw: 10.055, sent: 10.056, shown: 10.071))
        XCTAssertEqual(v[0],54,accuracy:0.0001)
        XCTAssertEqual(v[1],27,accuracy:0.0001)
        XCTAssertEqual(v[2],10,accuracy:0.0001)
        XCTAssertEqual(v[3],17,accuracy:0.0001)
        XCTAssertEqual(v.dropFirst(2).reduce(0,+),v[0],accuracy:0.0001)
    }
    func testExtrapolatedUsesForwardHalfStepTimestamp() throws {
        let a = FrameStamp(pts: 10.000, arrival: 10.018)
        let b = FrameStamp(pts: 10.034, arrival: 10.052)
        let ext = b.extrapolated(after: a)
        XCTAssertEqual(ext.pts, 10.051, accuracy: 0.0001)
        XCTAssertEqual(ext.latest, 10.034, accuracy: 0.0001)
        // Ready at 10.0535 (1.5 ms), released on 60 Hz slot at 10.0685, shown at 10.077 (26 ms total!)
        let v = try XCTUnwrap(ext.finish(began: 10.0521, ready: 10.0536, draw: 10.0686, sent: 10.0690, shown: 10.0770))
        XCTAssertEqual(v[0], 26.0, accuracy: 0.01)
        XCTAssertEqual(v[3], -17.0, accuracy: 0.01)
        XCTAssertEqual(v.dropFirst(2).reduce(0, +), v[0], accuracy: 0.0001)
    }
    func testUnpresentedAndInvalidTimestampsCannotInflateResults() {
        let s = FrameStamp(pts: 10, arrival: 10.010)
        for time in [0, .nan, .infinity, 10.014] {
            XCTAssertNil(s.finish(began: 10.011, ready: 10.012, draw: 10.013, sent: 10.015, shown: time))
        }
    }
}
