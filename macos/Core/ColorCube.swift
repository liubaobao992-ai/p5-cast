import Foundation

public struct CubeError: LocalizedError {
    let reason: String
    public var errorDescription: String? { reason }
    public init(_ reason: String) { self.reason = reason }
}

/// Immutable, red-fastest .cube samples. Identity comparison keeps preview
/// invalidation constant-time, even for a 65³ table.
public final class ColorCube: Equatable {
    public static func == (lhs: ColorCube, rhs: ColorCube) -> Bool { lhs === rhs }
    public let name: String
    public let size: Int
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>
    public let samples: [SIMD4<Float16>]
    public static let maxBytes = 24 * 1024 * 1024

    public init(name: String, size: Int = 17, transform: (SIMD3<Float>) -> SIMD3<Float>) {
        precondition((2...65).contains(size))
        self.name = name
        self.size = size
        minimum = .zero
        maximum = .one
        var values = [SIMD4<Float16>]()
        values.reserveCapacity(size * size * size)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let input = SIMD3(Float(r), Float(g), Float(b)) / Float(size - 1)
                    values.append(SIMD4(SIMD3<Float16>(transform(input)), 1))
                }
            }
        }
        samples = values
    }

    public init(name: String, data: Data) throws {
        guard data.count <= Self.maxBytes else { throw CubeError("LUT 文件超过 24 MB。") }
        guard let source = String(data: data, encoding: .utf8) else {
            throw CubeError("请使用 UTF-8 文本格式的 .cube 文件。")
        }
        var n = 0
        var lo: SIMD3<Float>?, hi: SIMD3<Float>?
        var values = [SIMD4<Float16>]()
        var lineNumber = 0
        func invalid() -> CubeError { CubeError("第 \(lineNumber) 行格式有误，请检查 .cube 文件。") }
        // Avoid building an array of lines proportional to the entire input.
        var rest = source.drop(while: { $0 == "\u{FEFF}" })
        while !rest.isEmpty {
            lineNumber += 1
            let row = rest.prefix(while: { !$0.isNewline })
            rest = rest[row.endIndex...].dropFirst()
            guard row.utf8.count <= 4096 else { throw invalid() }
            let parts = row.prefix(while: { $0 != "#" }).split(whereSeparator: \.isWhitespace)
            guard let first = parts.first else { continue }
            func triplet(_ offset: Int) throws -> SIMD3<Float> {
                guard parts.count == offset + 3, let x = Float(parts[offset]),
                      let y = Float(parts[offset + 1]), let z = Float(parts[offset + 2]),
                      x.isFinite, y.isFinite, z.isFinite,
                      max(abs(x), abs(y), abs(z)) <= 65504 else { throw invalid() }
                return SIMD3(x, y, z)
            }
            switch first {
            case "TITLE": guard values.isEmpty else { throw invalid() }
            case "LUT_1D_SIZE", "LUT_1D_INPUT_RANGE":
                throw CubeError("不支持一维或混合 LUT，请导出纯 3D .cube。")
            case "LUT_3D_SIZE":
                guard n == 0, parts.count == 2, let size = Int(parts[1]), (2...65).contains(size)
                else { throw CubeError("请使用网格边长 2 至 65 的 3D LUT。") }
                n = size
                values.reserveCapacity(n * n * n)
            case "DOMAIN_MIN":
                guard lo == nil, values.isEmpty else { throw invalid() }
                lo = try triplet(1)
            case "DOMAIN_MAX":
                guard hi == nil, values.isEmpty else { throw invalid() }
                hi = try triplet(1)
            case "LUT_3D_INPUT_RANGE":
                guard lo == nil, hi == nil, values.isEmpty, parts.count == 3,
                      let a = Float(parts[1]), let b = Float(parts[2]), a.isFinite, b.isFinite,
                      abs(a) <= 65504, abs(b) <= 65504 else { throw invalid() }
                lo = SIMD3(repeating: a)
                hi = SIMD3(repeating: b)
            default:
                guard n > 0, values.count < n * n * n else { throw invalid() }
                values.append(SIMD4(SIMD3<Float16>(try triplet(0)), 1))
            }
        }
        guard n > 0, values.count == n * n * n else { throw CubeError("LUT 数据不完整，请检查网格尺寸和采样行数。") }
        minimum = lo ?? .zero
        maximum = hi ?? .one
        for i in 0..<3 where maximum[i] - minimum[i] < 1e-7 {
            throw CubeError("LUT 输入范围无效，最大值必须大于最小值。")
        }
        self.name = name
        size = n
        samples = values
    }
}

/// A user's originals never become mutable app state. Only validated snapshots
/// are kept, and a second file with the same name cannot replace an earlier one.
public struct CubeLibrary {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    public func files() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
        return urls.filter { $0.pathExtension.lowercased() == "cube" &&
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public func load(_ url: URL, importing: Bool) throws -> ColorCube {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard url.pathExtension.lowercased() == "cube", info.isRegularFile == true else {
            throw CubeError("请选择一个 3D .cube 文件。")
        }
        guard let bytes = info.fileSize, bytes <= ColorCube.maxBytes else { throw CubeError("LUT 文件超过 24 MB。") }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let data = try input.read(upToCount: ColorCube.maxBytes + 1) ?? Data()
        let fm = FileManager.default
        var name = url.lastPathComponent
        if importing {
            let base = String(url.deletingPathExtension().lastPathComponent.drop(while: { $0 == "." }))
            let stem = base.isEmpty ? "LUT" : base
            name = stem + ".cube"
            var suffix = 2
            while fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
                let other = directory.appendingPathComponent(name)
                if (try? other.resourceValues(forKeys: [.fileSizeKey]).fileSize) == data.count,
                   (try? Data(contentsOf: other)) == data {
                    return try ColorCube(name: name, data: data)
                }
                name = "\(stem) (\(suffix)).cube"
                suffix += 1
            }
        }
        let result = try ColorCube(name: name, data: data)
        if importing {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        return result
    }
}
