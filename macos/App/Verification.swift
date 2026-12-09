import Foundation
import VeyraCore
import QuartzCore
import CoreVideo
import CoreMedia
import Metal

func require(_ condition: Bool, _ detail: String) throws {
    if !condition { throw VideoError(detail) }
}

func checkInterpolation() throws {
    let w = 1280, h = 720
    let pool = try PixelPool(width: w, height: h)
    let a = try testPattern(pool, offset: 0), b = try testPattern(pool, offset: 16)
    let engine = try Interpolation(width: w, height: h)
    let first = VideoFrame(a, time: CMTime(value: 20, timescale: 30))
    let last = VideoFrame(b, time: CMTime(value: 21, timescale: 30))
    let mid = try engine.midpoint(first, last)
    try require(mid.generated && abs(mid.time.seconds - 41.0/60) < 0.00001, "中间帧时间错误")
    let positions = [a, mid.buffer, b].map(brightCenter)
    print("VT midpoint test · object centers", positions)
    try require(positions[1] > positions[0] + 2 && positions[1] < positions[2] - 2, "中间帧重复或位移错误")
    try require(abs(positions[1] - (positions[0] + positions[2])/2) < 3, "中间帧偏离运动中心")
    let loopStart = ProcessInfo.processInfo.systemUptime
    for i in 0..<60 {
        try autoreleasepool {
            let x = VideoFrame(i % 2 == 0 ? a : b, time: CMTime(value: Int64(i + 30), timescale: 30))
            let y = VideoFrame(i % 2 == 0 ? b : a, time: CMTime(value: Int64(i + 31), timescale: 30))
            _ = try engine.midpoint(x, y)
        }
    }
    print(String(format: "VT 1280×720 · 60 inferences · %.2f ms/insert (warm, offline)", (ProcessInfo.processInfo.systemUptime - loopStart)*1000/60))
}

// The tests alone inspect CPU bytes. Use a textured patch so motion has a unique match.
func testPattern(_ pool: PixelPool, offset: Int) throws -> CVPixelBuffer {
    let p = try pool.make()
    CVPixelBufferLockBaseAddress(p, [])
    defer { CVPixelBufferUnlockBaseAddress(p, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
    memset(y, 16, stride * CVPixelBufferGetHeight(p))
    memset(CVPixelBufferGetBaseAddressOfPlane(p, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(p, 1) * CVPixelBufferGetHeightOfPlane(p, 1))
    for j in 210..<430 {
        for i in 300..<540 {
            y[j*stride+i+offset] = ((i/17 + j/19) % 2 == 0) ? 235 : 174
        }
    }
    return p
}

private func brightCenter(_ p: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(p, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
    let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
    var total = 0, weight = 0
    for j in 160..<470 {
        for i in 240..<640 {
            let v = max(0, Int(y[j*stride+i]) - 45)
            total += i*v
            weight += v
        }
    }
    return Double(total) / Double(max(1, weight))
}

func checkGPU() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw VideoError("Metal 不可用") }
    let renderer = try Renderer(device: device)
    let frame = VideoFrame(try testPattern(PixelPool(width: 1280, height: 720), offset: 0), time: .zero)
    func pixels(_ settings: Effects, _ width: Int = 1280, _ height: Int = 720) throws -> [UInt8] {
        let cmd = renderer.queue.makeCommandBuffer()!
        let result = try renderer.encode(frame, effects: settings, target: (width, height), command: cmd)
        try require(result.picture.width == width && result.picture.height == height, "输出尺寸错误")
        let storage = device.makeBuffer(length: width * height * 4, options: .storageModeShared)!
        let copy = cmd.makeBlitCommandEncoder()!
        copy.copy(from: result.picture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                  sourceSize: .init(width: width, height: height, depth: 1), to: storage,
                  destinationOffset: 0, destinationBytesPerRow: width*4, destinationBytesPerImage: width*height*4)
        copy.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        return Array(UnsafeBufferPointer(start: storage.contents().assumingMemoryBound(to: UInt8.self), count: width*height*4))
    }
    var settings = Effects()
    settings.spatial = false
    let raw = try pixels(settings)
    let top = (220*1280+320)*4
    let bright = max(raw[top], raw[top+17*4])
    try require(raw[0] < 2 && bright > 252 && raw[3] == 255, "NV12 视频范围黑白电平有误")
    settings.exposure = -1
    let graded = try pixels(settings)
    try require((126...129).contains(Int(max(graded[top], graded[top+17*4]))), "曝光调整无效")
    settings.exposure = 0
    settings.sharpen = 0.7
    settings.denoise = 0.4
    settings.fxaa = true
    let enhanced = try pixels(settings)
    try require(enhanced != raw, "着色器没有改变图像")
    settings.spatial = true
    let scaled = try pixels(settings, 2560, 1440)
    try require(scaled[0] < 5 && scaled[(500*2560+750)*4] > 120, "放大画面无效")
    try require(renderer.usingSpatial, "没有调用 MetalFX")
    print("Metal:", device.name, "· black/white", raw[0], bright, "· exposure −1 EV", max(graded[top],graded[top+17*4]), "· FXAA/detail OK · MetalFX 2560×1440 OK")
}

func checkFlow() throws {
    let pool = try PixelPool(width: 1280, height: 720)
    let a = try testPattern(pool, offset: 0)
    let b = try testPattern(pool, offset: 16)
    let first = VideoFrame(a, time: .zero)
    let next = VideoFrame(b, time: CMTime(value: 1, timescale: 30))
    let flow = VideoFlow()
    let config = FlowOptions(fps: 30, mode: .double, displayHz: 60)
    flow.submit(first, options: config)
    flow.submit(next, options: config)
    flow.drain()
    try require(flow.frames.pop()?.generated == false, "首帧错误")
    try require(flow.frames.pop()?.generated == true && flow.frames.pop()?.generated == false, "插帧顺序错误")
    flow.submit(first, options: config)
    flow.drain()
    try require(flow.frames.pop()?.generated == false && flow.frames.pop() == nil, "时间倒退时没有重置")
    let invalid = VideoFlow(factory: { _,_ in throw VideoError("模拟插帧不可用") })
    invalid.submit(first, options: config)
    invalid.submit(next, options: config)
    invalid.drain()
    try require(invalid.frames.pop() != nil && invalid.frames.pop()?.generated == false && invalid.frames.pop() == nil, "插帧失败后未保留原始画面")
    try require(invalid.metrics.snapshot().warning.contains("模拟插帧不可用"), "插帧失败缺少提示")
    let sixty = FlowOptions(fps: 60, mode: .double, displayHz: 60)
    try require(!sixty.interpolate && !sixty.half, "60 Hz 显示器不应丢弃原生 60 帧")
    let game = FlowOptions(fps: 59.94, mode: .game, displayHz: 60)
    try require(game.half && game.interpolate, "PS5 半速取样未启用")
    let rejected = VideoFlow(factory: { _,_ in throw VideoError("VT unavailable") })
    for i in 0..<6 {
        let frame = VideoFrame(a, time: CMTime(value: Int64(i), timescale: 60))
        rejected.submit(frame, options: game)
        rejected.drain()
        let output = rejected.frames.pop()
        if i >= 3 {
            try require(output?.time == frame.time && output?.generated == false, "插帧不可用时仍在抽掉 60 Hz 的原帧")
        }
    }
    var pa = first, pb = next
    let now = CACurrentMediaTime()
    pa.trace = FrameStamp(pts: now-0.04, arrival: now-0.035)
    pb.trace = FrameStamp(pts: now-0.008, arrival: now-0.003)
    let probe = VideoFlow()
    var deliveredGroups = 0
    probe.onFramesReady { deliveredGroups += 1 }
    probe.submit(pa, options: config)
    probe.submit(pb, options: config)
    probe.drain()
    try require(deliveredGroups == 2, "every input group must wake the preview once")
    probe.onFramesReady(nil)
    guard let r0 = probe.frames.pop()?.trace, let ri = probe.frames.pop()?.trace, let r1 = probe.frames.pop()?.trace else { throw VideoError("timing trace missing") }
    try require(abs(ri.pts-(now-0.024)) < 0.00001 && ri.latest == r1.pts && ri.arrival == r1.arrival, "midpoint timing error")
    try require(r1.ready >= ri.ready && ri.ready > ri.began && ri.began >= ri.arrival && r0.ready <= r1.began, "frame timing order error")
    let oldEpoch = probe.frames.generation
    probe.submit(pa, options: config)
    probe.resumeLivePresentation()
    probe.drain()
    try require(probe.frames.generation != oldEpoch && probe.frames.pop() == nil, "full-screen transition kept old frames")
    probe.submit(pb, options: config)
    probe.drain()
    try require(probe.frames.pop()?.generated == false && probe.frames.pop() == nil, "transition interpolated against stale frames")
    print("Latency stamps · real VT midpoint, live transition and original frame trace OK")
    print("Flow · ordered A/mid/B, timestamp reset, fallback, 60 Hz admission OK")
}

func checkUHD() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw VideoError("Metal 不可用") }
    let renderer = try Renderer(device: device)
    let pool = try PixelPool(width: 2560, height: 1440)
    let a = try testPattern(pool, offset: 0), b = try testPattern(pool, offset: 16)
    let engine = try Interpolation(width: 2560, height: 1440)
    var settings = Effects()
    settings.sharpen = 0.25
    settings.fxaa = true
    settings.denoise = 0.15
    let n = 90
    var start = 0.0
    var elapsed = [Double]()
    for i in 0..<(n+6) {
        try autoreleasepool {
            if i == 6 { start = ProcessInfo.processInfo.systemUptime }
            let frameStart = ProcessInfo.processInfo.systemUptime
            let previous = VideoFrame(i % 2 == 0 ? a : b, time: CMTime(value: Int64(i), timescale: 30))
            let current = VideoFrame(i % 2 == 0 ? b : a, time: CMTime(value: Int64(i+1), timescale: 30))
            if i == 0 { print("VT inference", engine.modelWidth, engine.modelHeight, "· input", previous.width, previous.height) }
            let mid = try engine.midpoint(previous, current)
            if i == 0 {
                try require(engine.usedGPUResize, "未在 GPU 预缩放参考帧")
                try require(mid.width == engine.modelWidth && mid.height == engine.modelHeight, "中间帧仍在单独放大")
                let decode = renderer.queue.makeCommandBuffer()!
                let picture = try renderer.encode(mid, effects: Effects(), target: (2560,1440), command: decode).original
                try require(picture.width == 2560 && picture.height == 1440, "中间帧显示分辨率错误")
                let rowBytes = 512*4
                let bytes = device.makeBuffer(length: rowBytes*360, options: .storageModeShared)!
                let copy = decode.makeBlitCommandEncoder()!
                copy.copy(from: picture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 160,y: 140,z: 0),
                          sourceSize: .init(width: 512,height: 360,depth: 1), to: bytes, destinationOffset: 0,
                          destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes*360)
                copy.endEncoding()
                decode.commit()
                decode.waitUntilCompleted()
                if let error = decode.error { throw error }
                let px = bytes.contents().assumingMemoryBound(to: UInt8.self)
                var sum = 0, weight = 0
                for j in 0..<360 {
                    for x in 0..<512 {
                        let intensity = max(0,Int(px[j*rowBytes + x*4]) - 30)
                        sum += (160 + x)*intensity
                        weight += intensity
                    }
                }
                let x = Double(sum)/Double(max(1,weight))
                try require(abs(x - 427.52) < 4, "1440p 插帧位置错误")
                print("VT 2560×1440 · object center", x)
            }
            for f in [mid, current] {
                let command = renderer.queue.makeCommandBuffer()!
                let result = try renderer.encode(f, effects: settings, target: (3840,2160), command: command)
                try require(result.picture.width == 3840 && result.picture.height == 2160 && renderer.usingSpatial, "4K 未实际放大")
                command.commit()
                command.waitUntilCompleted()
                if let error = command.error { throw error }
            }
            if i >= 6 { elapsed.append((ProcessInfo.processInfo.systemUptime - frameStart)*1000) }
        }
    }
    let throughput = Double(n*2)/(ProcessInfo.processInfo.systemUptime - start)
    print(String(format: "QHD → 4K · %d pairs · %.1f processed frames/s offline · P95 %.2f ms per pair", n, throughput, elapsed.sorted()[Int(Double(n)*0.95)]))
}

// The first transport sample below is a second copy. Its next two samples
// carry the same new image. Keeping all even slots would add a refresh.
func checkFirstCopies() throws {
    let pool = try PixelPool(width: 1280, height: 720)
    let a = try testPattern(pool, offset: 0), b = try testPattern(pool, offset: 48)
    for delayed in [true,false] {
        let flow = VideoFlow()
        var kept = [Int](), mids = 0
        let options = FlowOptions(fps: 60, mode: .game, displayHz: 60)
        var previous = -1.0
        for i in 0..<42 {
            let id = (i + (delayed ? 1 : 0))/2
            var x = VideoFrame(id.isMultiple(of:2) ? a : b, time: CMTime(value:Int64(i),timescale:60))
            x.liveCapture = true
            flow.submit(x,options:options)
            flow.drain()
            while let f = flow.frames.pop() {
                try require(f.time.seconds > previous, "首帧校正引起画面时间倒退")
                if previous >= 0 { try require(abs(f.time.seconds - previous - 1.0/60) < 0.00001, "首帧校正破坏 60 Hz 节奏") }
                previous = f.time.seconds
                if f.generated { mids += 1 }
                else { kept.append(Int((f.time.seconds*60).rounded())) }
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        let misaligned = kept.suffix(10).filter { $0.isMultiple(of:2) == delayed }
        try require(misaligned.isEmpty, "选到了同一画面的第二份")
        try require(mids == 20, "校正时少生成了中间帧")
        print("First copy check",delayed,"slots",kept,"insertions",mids)
    }
}
