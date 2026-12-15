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
    func pixels(_ source: VideoFrame, _ settings: Effects, _ width: Int, _ height: Int) throws -> [UInt8] {
        let cmd = renderer.queue.makeCommandBuffer()!
        let result = try renderer.encode(source, effects: settings, target: (width, height), command: cmd)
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
    let raw = try pixels(frame, settings, 1280, 720)
    try checkColorPipeline(pixels: pixels)
    let top = (220*1280+320)*4
    let bright = max(raw[top], raw[top+17*4])
    try require(raw[0] < 2 && bright > 252 && raw[3] == 255, "NV12 视频范围黑白电平有误")
    settings.exposure = -1
    let graded = try pixels(frame, settings, 1280, 720)
    try require((126...129).contains(Int(max(graded[top], graded[top+17*4]))), "曝光调整无效")
    settings.exposure = 0
    settings.sharpen = 0.7
    settings.denoise = 0.4
    settings.fxaa = true
    let enhanced = try pixels(frame, settings, 1280, 720)
    try require(enhanced != raw, "着色器没有改变图像")
    settings.spatial = true
    let scaled = try pixels(frame, settings, 2560, 1440)
    try require(scaled[0] < 5 && scaled[(500*2560+750)*4] > 120, "放大画面无效")
    try require(renderer.usingSpatial, "没有调用 MetalFX")

    // A 1×1 high-frequency checker at 2560×1440 is above the 1920×1080
    // Nyquist limit. Lanczos should low-pass it toward the source's 50% mean.
    let stripePool = try PixelPool(width: 2560, height: 1440)
    let stripe = try stripePool.make()
    CVPixelBufferLockBaseAddress(stripe, [])
    let stripeY = CVPixelBufferGetBaseAddressOfPlane(stripe, 0)!.assumingMemoryBound(to: UInt8.self)
    let stripeStride = CVPixelBufferGetBytesPerRowOfPlane(stripe, 0)
    for y in 0..<1440 {
        for x in 0..<2560 { stripeY[y * stripeStride + x] = ((x + y).isMultiple(of: 2)) ? 235 : 16 }
    }
    memset(CVPixelBufferGetBaseAddressOfPlane(stripe, 1)!, 128,
           CVPixelBufferGetBytesPerRowOfPlane(stripe, 1) * CVPixelBufferGetHeightOfPlane(stripe, 1))
    CVPixelBufferUnlockBaseAddress(stripe, [])
    var downscaleSettings = Effects()
    downscaleSettings.spatial = false
    let downscaled = try pixels(VideoFrame(stripe, time: .zero), downscaleSettings, 1920, 1080)
    try require(downscaled.count == 1920 * 1080 * 4 && renderer.usingDownscale && !renderer.usingSpatial,
                "缩小检查没有返回 1920×1080")
    var sum = 0, low = 255, high = 0
    for y in 400..<680 {
        for x in 700..<980 {
            let value = Int(downscaled[(y * 1920 + x) * 4])
            sum += value; low = min(low, value); high = max(high, value)
        }
    }
    let mean = Double(sum) / Double(280 * 280)
    try require((105...165).contains(mean) && high - low < 220,
                "Lanczos 高频缩小出现严重混叠")
    print("Metal:", device.name, "· black/white", raw[0], bright, "· exposure −1 EV", max(graded[top],graded[top+17*4]), "· FXAA/detail OK · MetalFX 2560×1440 · Lanczos 1920×1080 checker OK")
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
    let invalid = VideoFlow(factory: { _,_,_ in throw VideoError("模拟插帧不可用") })
    invalid.submit(first, options: config)
    invalid.submit(next, options: config)
    invalid.drain()
    try require(invalid.frames.pop() != nil && invalid.frames.pop()?.generated == false && invalid.frames.pop() == nil, "插帧失败后未保留原始画面")
    try require(invalid.metrics.snapshot().warning.contains("模拟插帧不可用"), "插帧失败缺少提示")
    let sixty = FlowOptions(fps: 60, mode: .double, displayHz: 60)
    try require(!sixty.interpolate && !sixty.half, "60 Hz 显示器不应丢弃原生 60 帧")
    let game = FlowOptions(fps: 59.94, mode: .game, displayHz: 60)
    try require(game.half && game.interpolate, "PS5 半速取样未启用")
    let rejected = VideoFlow(factory: { _,_,_ in throw VideoError("VT unavailable") })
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
    probe.onFramesReady { _ in deliveredGroups += 1 }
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

    let latency = Metrics()
    let shown = CACurrentMediaTime()
    let info = GenerationInfo(method: .interpolation, width: 1280, height: 720)
    latency.presented(shown, sent: shown - 0.003, generation: info, totalMS: 42, captureMS: 12, processMS: 7)
    latency.presented(shown + 0.016, sent: shown, generation: nil)
    latency.gpu(5)
    let measured = latency.snapshot()
    try require(measured.generation == info && measured.shownInserts == 1, "原帧覆盖了最近呈现的补帧尺寸")
    let requested = FlowOptions(fps: 60, mode: .game, displayHz: 60, fastLive: true, extrapolate: true)
    try require(measured.modeText(for: requested) == "游戏 30→60 · 插帧推理 1280×720",
                "外推回退时应显示实际插帧尺寸")
    try require(measured.modeText(for: sixty) == "原帧" && Report().modeText(for: requested) == "原帧",
                "未补帧时不应显示倍帧或补帧尺寸")
    var other = Report()
    other.generation = GenerationInfo(method: .extrapolation, width: 1920, height: 1080)
    try require(other.modeText(for: requested, short: true) == "外推 1920×1080", "外推尺寸不应写死为 2K")
    print("HUD · actual presented generation, fallback, 60 Hz passthrough and 1080p extrapolation OK")
    try require(measured.totalMS > 0 && measured.captureMS > 0 && measured.processMS > 0 &&
                measured.presentMS > 0 && measured.gpuMS > 0, "延迟自检未建立样本")
    latency.resetLatency()
    let cleared = latency.snapshot()
    latency.presented(shown + 0.032, sent: shown - 0.001, generation: info)
    try require(cleared.generation == nil && latency.snapshot().generation == nil, "切换模式后显示旧补帧尺寸")
    let expired = Metrics()
    expired.presented(shown - 2, sent: shown - 2.01, generation: info)
    try require(expired.snapshot().generation == nil, "停止补帧后仍显示旧补帧尺寸")
    try require(cleared.totalMS == 0 && cleared.captureMS == 0 && cleared.processMS == 0 &&
                cleared.presentMS == 0 && cleared.gpuMS == 0, "完整流重置未清空延迟")
    print("Latency stamps · real VT midpoint, live transition and original frame trace OK")
    print("Flow · ordered A/mid/B, timestamp reset, fallback, 60 Hz admission OK")
}

func checkUHD() throws {
    try checkQuickMidpoint()
    try checkMidpointEdges()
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
            var previous = VideoFrame(i % 2 == 0 ? a : b, time: CMTime(value: Int64(i), timescale: 30))
            var current = VideoFrame(i % 2 == 0 ? b : a, time: CMTime(value: Int64(i+1), timescale: 30))
            if i == 0 { print("VT inference", engine.modelWidth, engine.modelHeight, "· input", previous.width, previous.height) }
            // Exercise live QHD on both the cold and cached reference paths.
            // Also verify that normal movie frames still use standalone VT.
            let live = i != 3
            previous.liveCapture = live
            current.liveCapture = live
            let mid = try engine.midpoint(previous, current)
            try require(mid.generation == GenerationInfo(method: .interpolation, width: engine.modelWidth,
                                                        height: engine.modelHeight), "插帧尺寸误用了显示尺寸")
            if #available(macOS 27, *), engine.modelWidth == 1920, engine.modelHeight == 1080 {
                try require(engine.usedJointSubmission == live, "采集与文件插帧路径选择错误")
            }
            try require(mid.generated && current.width == 2560 && current.height == 1440 &&
                        abs(mid.time.seconds - (previous.time.seconds + current.time.seconds)/2) < 0.00001,
                        "插帧时间错误或原图尺寸改变")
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

// Verify a real shifted pattern on both interpolation paths. Keep all
// readback and CPU access confined to the synthetic acceptance test.
private func checkQuickMidpoint() throws {
    let pool = try PixelPool(width: 2560, height: 1440)
    let a = try testPattern(pool, offset: 0)
    let b = try testPattern(pool, offset: 32)
    // A stationary fine stripe next to the moving patch. This must survive
    // interpolation without copying the moving object's previous position.
    for buffer in [a,b] {
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for j in 160..<280 {
            for i in 820..<940 { y[j*stride+i] = i.isMultiple(of: 2) ? 80 : 192 }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
    }
    var first = VideoFrame(a, time: CMTime(value: 30, timescale: 30))
    var next = VideoFrame(b, time: CMTime(value: 31, timescale: 30))
    first.liveCapture = true
    next.liveCapture = true
    let engine = try Interpolation(width: 2560, height: 1440, fastLive: true)
    let result = try engine.midpoint(first, next)
    try require(result.generated && result.displayWidth == 2560 && result.displayHeight == 1440 &&
                result.width == 1280 && result.height == 720, "2K 快速插帧尺寸错误")
    try require(abs(result.time.seconds - 61.0/60) < 0.00001, "2K 中间帧时间错误")
    if #available(macOS 27, *) { try require(engine.usedJointSubmission, "没有合并 2K 参考图处理") }
    guard let gpu = MTLCreateSystemDefaultDevice() else { throw VideoError("Metal 不可用") }
    let renderer = try Renderer(device: gpu)
    guard let command = renderer.queue.makeCommandBuffer() else {throw VideoError("无法创建测试指令")}
    try checkFullscreenCopy(renderer, frame: result)
    try checkFullscreenCopy(renderer, frame: next)
    let decoded = try renderer.encode(result, effects: Effects(), target: (2560,1440), command: command).original
    try require(decoded.width==2560 && decoded.height==1440, "2K 输出缩小")
    let rowBytes = 1024*4
    let bytes = gpu.makeBuffer(length: rowBytes * 512,options: .storageModeShared)!
    let copy = command.makeBlitCommandEncoder()!
    copy.copy(from:decoded,sourceSlice:0,sourceLevel:0,sourceOrigin:.init(),sourceSize:.init(width:1024,height:512,depth:1),
              to:bytes,destinationOffset:0,destinationBytesPerRow:rowBytes,destinationBytesPerImage:rowBytes*512)
    copy.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error {throw error}
    let px = bytes.contents().assumingMemoryBound(to:UInt8.self)
    let contrast = Int(px[215*rowBytes+881*4])-Int(px[215*rowBytes+880*4])
    print("QHD static stripe contrast",contrast)
    try require(contrast > 112, "2K 静态图案的精细纹理丢失")
    var weighted=0, mass=0
    for j in 160..<470 {
        for i in 240..<640 {
            let value=max(0, Int(px[j*rowBytes+i*4])-35)
            weighted+=i*value
            mass+=value
        }
    }
    let center=Double(weighted)/Double(max(1,mass))
    try require(abs(center-435.52)<4,"恢复静态细节后运动位置错误")
    print("QHD decoded midpoint center",center)
    let frame = result.buffer
    CVPixelBufferLockBaseAddress(frame, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
    let p = CVPixelBufferGetBaseAddressOfPlane(frame, 0)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
    var sum=0, weight=0
    for j in 70..<245 {
        for i in 90..<350 {
            let v = max(0, Int(p[j*stride+i])-45)
            sum += (2*i)*v
            weight += v
        }
    }
    let measured = Double(sum) / Double(max(weight, 1)) + 0.5
    try require(abs(measured-435.52) < 4, "2K 中间帧的运动中心不正确")
    print("QHD fast midpoint · object center", measured, "· original 2560×1440 · inference 1280×720")
}

/// Validate the fullscreen copy against the pixels returned by the normal 4K scaler.
private func checkFullscreenCopy(_ renderer: Renderer, frame: VideoFrame) throws {
    let dimensions = (3840, 2160)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
        width: dimensions.0, height: dimensions.1, mipmapped: false)
    descriptor.storageMode = .private
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    let device = renderer.device
    guard let destination = device.makeTexture(descriptor: descriptor),
          let command = renderer.queue.makeCommandBuffer() else { throw VideoError("无法创建 4K 测试纹理") }
    var effects = Effects()
    effects.fxaa = true
    effects.sharpen = 0.18
    let scaled = try renderer.encode(frame, effects: effects, target: dimensions, command: command)
    try require(renderer.usingSpatial && renderer.copyFullscreen(scaled.picture, to: destination, command: command),
                "无法复制 MetalFX 4K 输出")
    let width = 768, height = 384, stride = width * 4
    guard let first = device.makeBuffer(length: stride * height, options: .storageModeShared),
          let second = device.makeBuffer(length: stride * height, options: .storageModeShared),
          let blit = command.makeBlitCommandEncoder() else { throw VideoError("无法比较 4K 像素") }
    for (texture, buffer) in [(destination,first),(scaled.picture,second)] {
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x:350,y:260,z:0),
                  sourceSize: MTLSize(width:width,height:height,depth:1), to: buffer, destinationOffset:0,
                  destinationBytesPerRow:stride, destinationBytesPerImage:stride*height)
    }
    blit.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error { throw error }
    let a = first.contents().assumingMemoryBound(to: UInt8.self)
    let b = second.contents().assumingMemoryBound(to: UInt8.self)
    var worst = 0, light = 0, dark = 0
    for i in Swift.stride(from: 0, to: stride * height, by: 4) {
        light += a[i] > 150 ? 1 : 0
        dark += a[i] < 35 ? 1 : 0
        for c in 0..<4 { worst = max(worst, abs(Int(a[i+c]) - Int(b[i+c]))) }
    }
    try require(light > 100 && dark > 100 && worst == 0, "4K 两种输出路径的像素不一致")
    print("UHD MetalFX fullscreen copy · generated", frame.generated, "· maximum byte difference", worst)
}

// A stable glyph edge should survive softer inference. An object crossing a flat
// background must remain visible even when both original frames show background.
private func checkMidpointEdges() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw VideoError("没有 Metal 设备") }
    func lumaFrame(_ width: Int, _ height: Int, _ value: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
        let pool = try PixelPool(width: width, height: height)
        let buffer = try pool.make()
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            for col in 0..<width { base[row * stride + col] = value(col, row) }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128,
               CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
        return buffer
    }
    let reference = try lumaFrame(64, 32) { x, y in y < 18 && (32..<46).contains(x) ? 200 : 48 }
    let model = try lumaFrame(32, 16) { x, y in
        if y < 9 && x == 15 { return 90 }
        if y < 9 && x == 16 { return 153 }
        if y < 9 && (17..<23).contains(x) { return 200 }
        if y >= 11 && (26..<30).contains(x) { return 200 }
        return 48
    }
    var middle = VideoFrame(model, time: CMTime(value: 1, timescale: 60), method: .interpolation)
    middle.presentationSize = (64, 32)
    middle.detailReferences = (reference, reference)
    let renderer = try Renderer(device: device)
    let cmd = renderer.queue.makeCommandBuffer()!
    let output = try renderer.encode(middle, effects: Effects(), target: (64,32), command: cmd).picture
    let stride = 64 * 4
    let buffer = device.makeBuffer(length: stride * 32, options: .storageModeShared)!
    let blit = cmd.makeBlitCommandEncoder()!
    blit.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
              sourceSize: .init(width: 64, height: 32, depth: 1), to: buffer,
              destinationOffset: 0, destinationBytesPerRow: stride, destinationBytesPerImage: stride * 32)
    blit.endEncoding()
    cmd.commit()
    cmd.waitUntilCompleted()
    if let error = cmd.error { throw error }
    let pixels = buffer.contents().assumingMemoryBound(to: UInt8.self)
    let dark = pixels[8 * stride + 31 * 4], light = pixels[8 * stride + 32 * 4]
    let crossing = pixels[25 * stride + 55 * 4]
    print("Midpoint stationary edge and crossing luminance", dark, light, crossing)
    try require(dark < 52 && light > 198 && crossing > 180, "插帧静态轮廓变软或移动物体被原帧覆盖")
}

func checkExtrapolation() throws {
    let w = 2560, h = 1440
    let pool = try PixelPool(width: w, height: h)
    func makeScene(offset: Int, invertBackground: Bool = false) throws -> CVPixelBuffer {
        let pb = try pool.make()
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        memset(y, invertBackground ? 200 : 24, stride * h)
        memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 128,
               CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * (h / 2))
        if !invertBackground {
            // Moving textured patch (x: 640..<1280, y: 360..<1080)
            for j in 360..<1080 {
                for i in 640..<1280 {
                    y[j * stride + i + offset] = (((i / 17) + (j / 19)) % 2 == 0) ? 230 : 120
                }
            }
            // Static high-contrast colored HUD bar at top-left (x: 80..<240, y: 80..<112)
            let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for j in 80..<112 {
                for i in 80..<240 {
                    y[j * stride + i] = ((i / 4) % 2 == 0) ? 235 : 20
                }
            }
            for j in 40..<56 {
                for i in 40..<120 {
                    uv[j * uvStride + i * 2] = 90
                    uv[j * uvStride + i * 2 + 1] = 220
                }
            }
        }
        return pb
    }
    let aBuf = try makeScene(offset: 0)
    let bBuf = try makeScene(offset: 16)
    let cCut = try makeScene(offset: 0, invertBackground: true)
    let engine = try Extrapolator(width: w, height: h)
    let fA = VideoFrame(aBuf, time: CMTime(value: 20, timescale: 30))
    let fB = VideoFrame(bBuf, time: CMTime(value: 21, timescale: 30))
    let ext = try engine.extrapolate(fA, fB)
    try require(ext.generated && ext.width == w && ext.height == h && ext.presentationSize == nil,
                "外推输出未保持原生 2560×1440")
    try require(abs(ext.time.seconds - 43.0 / 60.0) < 0.0001, "外推时间戳错误")

    // Measure moving patch centroid in native 2560x1440 luma plane.
    func centroid(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        var sum = 0.0, weight = 0.0
        for j in 320..<1120 {
            for i in 600..<1400 {
                let v = Int(y[j * stride + i]) - 40
                if v > 0 { sum += Double(i * v); weight += Double(v) }
            }
        }
        return sum / max(1, weight)
    }
    let cA = centroid(aBuf), cB = centroid(bBuf), cExt = centroid(ext.buffer)
    let expected = cB + 0.5 * (cB - cA)
    print(String(format: "Extrapolate 2560×1440 · centers A=%.2f B=%.2f Ext=%.2f (expected %.2f, err %.2f px)",
                 cA, cB, cExt, expected, abs(cExt - expected)))
    try require(abs(cExt - expected) < 2.5, "外推运动中心偏移过大")

    // Verify static HUD bar exact preservation.
    CVPixelBufferLockBaseAddress(bBuf, .readOnly)
    CVPixelBufferLockBaseAddress(ext.buffer, .readOnly)
    let bY = CVPixelBufferGetBaseAddressOfPlane(bBuf, 0)!.assumingMemoryBound(to: UInt8.self)
    let eY = CVPixelBufferGetBaseAddressOfPlane(ext.buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    let bStride = CVPixelBufferGetBytesPerRowOfPlane(bBuf, 0)
    let eStride = CVPixelBufferGetBytesPerRowOfPlane(ext.buffer, 0)
    let bUV = CVPixelBufferGetBaseAddressOfPlane(bBuf, 1)!.assumingMemoryBound(to: UInt8.self)
    let eUV = CVPixelBufferGetBaseAddressOfPlane(ext.buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    let bUVStride = CVPixelBufferGetBytesPerRowOfPlane(bBuf, 1)
    let eUVStride = CVPixelBufferGetBytesPerRowOfPlane(ext.buffer, 1)
    var maxHudErr = 0, maxHudChromaErr = 0
    for j in 82..<110 {
        for i in 82..<238 {
            maxHudErr = max(maxHudErr, abs(Int(eY[j * eStride + i]) - Int(bY[j * bStride + i])))
        }
    }
    for j in 41..<55 {
        for i in 41..<119 {
            maxHudChromaErr = max(maxHudChromaErr, abs(Int(eUV[j * eUVStride + i * 2]) - Int(bUV[j * bUVStride + i * 2])))
            maxHudChromaErr = max(maxHudChromaErr, abs(Int(eUV[j * eUVStride + i * 2 + 1]) - Int(bUV[j * bUVStride + i * 2 + 1])))
        }
    }
    CVPixelBufferUnlockBaseAddress(ext.buffer, .readOnly)
    CVPixelBufferUnlockBaseAddress(bBuf, .readOnly)
    try require(maxHudErr <= 2 && maxHudChromaErr <= 2,
                "静态 HUD 清晰度受损（lumaErr=\(maxHudErr), chromaErr=\(maxHudChromaErr)）")

    // Verify scene-cut clean fallback.
    let cutOut = try engine.extrapolate(fB, VideoFrame(cCut, time: CMTime(value: 22, timescale: 30)))
    CVPixelBufferLockBaseAddress(cutOut.buffer, .readOnly)
    let cutY = CVPixelBufferGetBaseAddressOfPlane(cutOut.buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    let cutVal = Int(cutY[500 * CVPixelBufferGetBytesPerRowOfPlane(cutOut.buffer, 0) + 900])
    CVPixelBufferUnlockBaseAddress(cutOut.buffer, .readOnly)
    try require(abs(cutVal - 200) <= 2, "转场切镜头未干净回退（got \(cutVal)）")

    // Verify thin fast-moving object tracking (width=24px moving +24px, blurred at L5 but caught by L3/L2 PatchMatch).
    let thinA = try pool.make()
    let thinB = try pool.make()
    for (pb, off) in [(thinA, 0), (thinB, 24)] {
        CVPixelBufferLockBaseAddress(pb, [])
        let ty = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let ts = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        memset(ty, 24, ts * h)
        memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * (h / 2))
        for j in 500..<940 {
            for i in 1200..<1224 {
                ty[j * ts + i + off] = (((i / 4) + (j / 6)) % 2 == 0) ? 235 : 165
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
    }
    engine.reset()
    let thinExt = try engine.extrapolate(VideoFrame(thinA, time: CMTime(value: 10, timescale: 30)),
                                         VideoFrame(thinB, time: CMTime(value: 11, timescale: 30)))
    func thinCentroid(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        var sum = 0.0, weight = 0.0
        for j in 490..<950 {
            for i in 1180..<1280 {
                let v = Int(y[j * stride + i]) - 40
                if v > 0 { sum += Double(i * v); weight += Double(v) }
            }
        }
        return sum / max(1, weight)
    }
    let tcA = thinCentroid(thinA), tcB = thinCentroid(thinB), tcExt = thinCentroid(thinExt.buffer)
    let tcExp = tcB + 0.5 * (tcB - tcA)
    print(String(format: "Extrapolate thin 24px object · A=%.2f B=%.2f Ext=%.2f (expected %.2f, err %.2f px)",
                 tcA, tcB, tcExt, tcExp, abs(tcExt - tcExp)))
    try require(abs(tcExt - tcExp) < 3.0, "细小快速物体外推跟踪偏移过大（err=\(abs(tcExt - tcExp))）")

    // Warm GPU benchmark at native 2560x1440.
    var gpuTimes = [Double]()
    for i in 0..<35 {
        try autoreleasepool {
            let x = VideoFrame(i % 2 == 0 ? aBuf : bBuf, time: CMTime(value: Int64(30 + i), timescale: 30))
            let y = VideoFrame(i % 2 == 0 ? bBuf : aBuf, time: CMTime(value: Int64(31 + i), timescale: 30))
            _ = try engine.extrapolate(x, y)
            if i >= 5 { gpuTimes.append(engine.lastGpuMS) }
        }
    }
    gpuTimes.sort()
    print(String(format: "Extrapolate 2560×1440 · GPU med %.2f ms · P95 %.2f ms · HUD err %d",
                 gpuTimes[gpuTimes.count / 2], gpuTimes[Int(Double(gpuTimes.count) * 0.95)], maxHudErr))

    // Verify VideoFlow single-frame 60 Hz capture cadence with extrapolation!
    let flow = VideoFlow()
    var wakes = [Int]()
    flow.onFramesReady { count in wakes.append(count) }
    let opts = FlowOptions(fps: 60, mode: .game, displayHz: 60, fastLive: true, extrapolate: true)
    let s0 = VideoFrame(aBuf, time: CMTime(value: 0, timescale: 60))
    let s1 = VideoFrame(aBuf, time: CMTime(value: 1, timescale: 60))
    let s2 = VideoFrame(bBuf, time: CMTime(value: 2, timescale: 60))
    let s3 = VideoFrame(bBuf, time: CMTime(value: 3, timescale: 60))
    flow.submit(s0, options: opts); flow.drain()
    try require(flow.frames.pop(liveSingle: true)?.generated == false, "外推首帧未立即输出")
    flow.submit(s1, options: opts); flow.drain()
    try require(flow.frames.pop(liveSingle: true) == nil, "仅有一帧原图时不应外推")
    flow.submit(s2, options: opts); flow.drain()
    try require(flow.frames.pop(liveSingle: true)?.generated == false, "第二张原帧未立即输出")
    flow.submit(s3, options: opts); flow.drain()
    let released = flow.frames.pop(liveSingle: true)
    try require(released?.generation == GenerationInfo(method: .extrapolation, width: w, height: h),
                "没有记录实际外推帧尺寸")
    try require(released?.generated == true && released?.width == w && released?.height == h,
                "60 Hz 重复槽位未释放原生 2560×1440 外推帧")
    try require(wakes.allSatisfy { $0 == 1 }, "外推模式应逐帧单发而非成对连发")
}
