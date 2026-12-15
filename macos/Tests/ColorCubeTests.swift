import XCTest
import VeyraCore

final class ColorCubeTests: XCTestCase {
    private let rows = "0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1"
    private func parse(_ text: String) throws -> ColorCube {
        try ColorCube(name: "test", data: Data(text.utf8))
    }
    func testStandardCubeAndDomain() throws {
        let text = "\u{FEFF}TITLE \"日落\"\n# hello\nDOMAIN_MIN -1 0 1e-1\nDOMAIN_MAX 1 2 1\nLUT_3D_SIZE\t2 # grid\n" + rows
        let cube = try parse(text.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(cube.size, 2)
        XCTAssertEqual(cube.minimum, SIMD3(-1, 0, 0.1))
        XCTAssertEqual(cube.maximum, SIMD3(1, 2, 1))
        XCTAssertEqual(cube.samples[1], SIMD4(1, 0, 0, 1))
        XCTAssertEqual(cube.samples[4], SIMD4(0, 0, 1, 1))
        XCTAssertEqual(cube.samples, ColorCube(name: "", size: 2) { $0 }.samples)
    }
    func testInputRangeAndExtendedValues() throws {
        let cube = try parse("LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE -1 2\n" + rows.replacingOccurrences(of: "1 0 0", with: "1.25 0 -0.125"))
        XCTAssertEqual(cube.minimum, SIMD3(repeating: -1))
        XCTAssertEqual(cube.maximum, SIMD3(repeating: 2))
        XCTAssertEqual(cube.samples[1], SIMD4(1.25, 0, -0.125, 1))
    }
    func testRejectsUnsafeOrAmbiguousTables() {
        let ok = "LUT_3D_SIZE 2\n" + rows
        for text in ["", rows, "LUT_3D_SIZE 1\n" + rows, "LUT_3D_SIZE 66\n" + rows, "LUT_1D_SIZE 8\n" + ok,
                     "LUT_3D_SIZE 2\n" + ok, "DOMAIN_MAX 1 0 1\n" + ok, "LUT_3D_INPUT_RANGE -1 1\nDOMAIN_MIN 0 0 0\n" + ok,
                     "DOMAIN_MIN 1 0 0\n" + ok, String(ok.dropLast(6)), ok + "\n0 0 0",
                     ok + "\nTITLE test", "LUT_3D_SIZE 2\nnan 0 0\n" + rows.dropFirst(6),
                     "LUT_3D_SIZE 2\n0 inf 0\n" + rows.dropFirst(6), "LUT_3D_SIZE 2\n0 1 70000\n" + rows.dropFirst(6)] {
            XCTAssertThrowsError(try parse(text), text)
        }
        XCTAssertThrowsError(try ColorCube(name: "", data: Data([0xff, 0xff])))
        XCTAssertThrowsError(try ColorCube(name: "", data: Data(count: ColorCube.maxBytes + 1)))
    }
    func testLibraryCopiesAfterValidationAndDeduplicates() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let library = CubeLibrary(directory: temp.appendingPathComponent("library"))
        let url = temp.appendingPathComponent("夜景.CUBE")
        try Data("bad".utf8).write(to: url)
        XCTAssertThrowsError(try library.load(url, importing: true))
        XCTAssertTrue(library.files().isEmpty)
        let source = Data(("LUT_3D_SIZE 2\n" + rows).utf8)
        try source.write(to: url)
        let original = try library.load(url, importing: true)
        XCTAssertEqual(try library.load(url, importing: true).name, original.name)
        XCTAssertEqual(library.files().count, 1)
        try (source + Data("\n".utf8)).write(to: url)
        XCTAssertNotEqual(try library.load(url, importing: true).name, original.name)
        try fm.removeItem(at: url)
        XCTAssertEqual(library.files().count, 2)
        let copy = library.directory.appendingPathComponent(original.name)
        XCTAssertEqual(try Data(contentsOf: copy), source)
        XCTAssertEqual(try library.load(copy, importing: false).samples, original.samples)
    }
}
