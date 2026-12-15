import XCTest
@testable import VeyraCore

final class RadioPositionTests: XCTestCase {
    let area = CGSize(width: 1312, height: 704)
    let box = CGSize(width: 312, height: 104)

    func testDragAndRestore() {
        let original = RadioPosition(saved: [0.5, 0.5])
        let moved = original.moved(by: CGSize(width: -250, height: 150), in: area, box: box)
        XCTAssertEqual(moved.origin(in: area, box: box), CGPoint(x: 250, y: 450))
        XCTAssertEqual(RadioPosition(saved: moved.saved), moved)
        XCTAssertEqual(moved.origin(in: CGSize(width: 812, height: 504), box: box), CGPoint(x: 125, y: 300))
    }

    func testClampsAllCornersAndAdaptsToLines() {
        for dx in [-4000.0, 4000.0] {
            for dy in [-4000.0, 4000.0] {
                let moved = RadioPosition().moved(by: CGSize(width: dx, height: dy), in: area, box: box)
                let origin = moved.origin(in: area, box: CGSize(width: 400, height: 270))
                XCTAssertEqual(origin, CGPoint(x: dx < 0 ? 0 : 912, y: dy < 0 ? 0 : 434))
            }
        }
    }

    func testInvalidDefaultsAndNoTravel() {
        for saved: [Double] in [[], [1], [1, -1], [.nan, 1], [0, .infinity]] {
            XCTAssertEqual(RadioPosition(saved: saved), RadioPosition())
        }
        let position = RadioPosition(saved: [0.2, 0.8])
        XCTAssertEqual(position.moved(by: CGSize(width: 80, height: 70), in: box, box: box), position)
        XCTAssertEqual(position.origin(in: .zero, box: box), .zero)
    }
}
