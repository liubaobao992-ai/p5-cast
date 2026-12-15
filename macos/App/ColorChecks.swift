import Foundation
import CoreMedia
import CoreVideo
import VeyraCore

/// Only the offline self-test reads pixels. Neutral and colored ramps exercise
/// all three axes, including coordinates between grid points.
func checkColorPipeline(pixels: (VideoFrame, Effects, Int, Int) throws -> [UInt8]) throws {
    let w = 256, h = 128
    let ramp = try PixelPool(width: w, height: h).make()
    CVPixelBufferLockBaseAddress(ramp, [])
    for plane in 0...1 {
        let p = CVPixelBufferGetBaseAddressOfPlane(ramp, plane)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(ramp, plane)
        for y in 0..<(h >> plane) {
            for x in 0..<w {
                let code = plane == 0 ? 16 + x * 219 / 255 : (y < 32 ? 128 : (x % 2 == 0 ? 94 : 163))
                p[y * stride + x] = UInt8(code)
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(ramp, [])
    let input = VideoFrame(ramp, time: .zero)
    func draw(_ fx: Effects) throws -> [UInt8] { try pixels(input, fx, w, h) }
    let original = try draw(Effects())
    for path in [\Effects.shadows, \.highlights, \.midtones, \.vibrance, \.temperature, \.tint, \.saturation, \.contrast] {
        var grade = Effects()
        grade[keyPath: path] = 0.7
        try require(try draw(grade) != original, "调色参数无效 \(path)")
    }

    var fx = Effects()
    fx.lut = ColorCube(name: "identity", size: 2) { $0 }
    try require(try draw(fx) == original, "恒等 LUT 改变了画面")
    // Red-fastest values for (R,G,B) -> (B,R,G), sampled in a narrower input domain.
    let text = """
    LUT_3D_SIZE 2
    DOMAIN_MIN 0.1 0.2 0.3
    DOMAIN_MAX 0.9 0.8 0.7
    0 0 0
    0 1 0
    0 0 1
    0 1 1
    1 0 0
    1 1 0
    1 0 1
    1 1 1
    """
    fx.lut = try ColorCube(name: "channels.cube", data: Data(text.utf8))
    for strength: Float in [1, 0.37, 0] {
        fx.lutStrength = strength
        let result = try draw(fx)
        var error: Float = 0
        for i in stride(from: 0, to: result.count, by: 4) {
            for c in 0..<3 {
                let source = Float(original[i + c])
                let offset = [1, 2, 0][c] // BGRA -> G,R,B
                let floor = [Float(0.2), 0.1, 0.3][c]
                let value = (Float(original[i + offset]) - floor * 255) / (1 - 2 * floor)
                let expected = source * (1 - strength) + min(255, max(0, value)) * strength
                error = max(error, abs(Float(result[i + c]) - expected))
            }
        }
        try require(error <= 1, "3D LUT 采样或混合错误，最大误差 \(error)")
    }
    fx.lutStrength = 1
    fx.lutEnabled = false
    try require(try draw(fx) == original, "关闭 LUT 后仍有偏色")
    fx.lutEnabled = true
    fx.exposure = -1
    fx.bypass = true
    try require(try draw(fx) == original, "原图旁路未生效")
    fx.bypass = false
    fx.compare = true
    fx.lut = FilmLook.mono.cube
    let mono = try draw(fx)
    try require(mono != original && abs(Int(mono[4 * 255]) - 128) <= 2, "曝光与 LUT 顺序错误")
    for i in stride(from: 0, to: mono.count, by: 4) {
        try require(mono[i] == mono[i+1] && mono[i+1] == mono[i+2], "黑白 LUT 有色偏")
    }
    for preset in FilmLook.allCases where preset != .original {
        var effects = Effects()
        effects.lut = preset.cube
        try require(try draw(effects) != original, "内置 LUT 未生效")
    }
    print("Metal grade · 8 controls, identity, RGB axes/domain, 0/37/100% mix, bypass, five looks OK")
}

func checkColorSession(_ state: Session) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("测试.cube")
    let source = "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
    try Data(source.utf8).write(to: url)
    let flow = state.flow
    let epoch = flow.frames.generation
    let mode = state.mode
    state.effects.temperature = -0.3
    state.open(url)
    try require(spin(until: { !state.loadingLUT }, timeout: 3) && state.effects.lut?.name == url.lastPathComponent,
                "LUT 导入失败")
    let active = state.effects.lut
    state.effects.lutStrength = 0.64
    try Data("not a LUT".utf8).write(to: url)
    state.open(url)
    try require(spin(until: { !state.loadingLUT }, timeout: 3) && state.lutError != nil &&
                state.effects.lut === active && state.effects.lutStrength == 0.64, "无效 LUT 覆盖了当前设置")
    state.resetColor()
    try require(state.effects.temperature == 0 && state.effects.lut === active, "重置调色影响 LUT")
    if let saved = state.customLUTs.first {
        state.loadLUT(saved)
        state.selectLook(FilmLook.amber.cube)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        try require(state.effects.lut === FilmLook.amber.cube, "异步导入覆盖最新选择")
    }
    state.selectLook(nil)
    try require(state.mode == mode && flow === state.flow && epoch == flow.frames.generation && state.kind == .demo,
                "调色或导入意外切换来源或重置补帧队列")
    print("Color session · import, invalid file recovery, latest selection, independent reset, stable flow OK")
}
