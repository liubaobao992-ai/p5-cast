import Foundation
import VeyraCore
import Metal

enum FilmLook: String, CaseIterable, Identifiable {
    case original = "无 LUT", cinema = "青橙电影", clear = "晴空", amber = "暖阳", matte = "柔雾", mono = "银盐黑白"
    var id: String { rawValue }

    // Build the preset cubes once. The same tables drive thumbnails and video.
    private static let tables = Dictionary(uniqueKeysWithValues: allCases.map { style in
        (style, ColorCube(name: style.rawValue) { rgb in
            let y = rgb.x * 0.2126 + rgb.y * 0.7152 + rgb.z * 0.0722
            let gray = SIMD3<Float>(repeating: y)
            let chroma = rgb - gray
            let curve = y * (1 - y) * (2 * y - 1)
            switch style {
            case .original: return rgb
            case .cinema:
                let cool = SIMD3<Float>(-0.055, 0.048, 0.085) * (1 - y)
                let warm = SIMD3<Float>(0.11, 0.018, -0.084) * y
                return gray + chroma * 1.09 + curve * 0.62 + cool + warm
            case .clear:
                return gray + chroma * 1.19 + curve * 0.28 + SIMD3<Float>(-0.058, 0.036, 0.123) * (1 - y * y)
            case .amber:
                return rgb * SIMD3<Float>(1.09, 1.005, 0.84) + SIMD3<Float>(0.063, 0.021, 0.005)
            case .matte:
                return (gray + chroma * 0.65) * 0.87 + SIMD3<Float>(0.093, 0.079, 0.116)
            case .mono:
                return gray + curve * 0.83
            }
        })
    })
    var cube: ColorCube? { self == .original ? nil : Self.tables[self] }
}

/// Upload immutable RGBA half-float samples only when the selected table changes.
/// Metal retains the texture until in-flight frames have finished using it.
final class GradeTexture {
    let cube: ColorCube
    let texture: MTLTexture
    init(_ cube: ColorCube, device: MTLDevice) throws {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = .rgba16Float
        d.width = cube.size
        d.height = cube.size
        d.depth = cube.size
        d.storageMode = .shared
        d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { throw VideoError("无法分配 LUT 纹理") }
        let row = cube.size * MemoryLayout<SIMD4<Float16>>.stride
        cube.samples.withUnsafeBytes {
            texture.replace(region: MTLRegionMake3D(0, 0, 0, cube.size, cube.size, cube.size),
                mipmapLevel: 0, slice: 0, withBytes: $0.baseAddress!,
                bytesPerRow: row, bytesPerImage: row * cube.size)
        }
        self.cube = cube
        self.texture = texture
    }
}
