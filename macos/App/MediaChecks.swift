import AVFoundation
import Foundation
import Metal
import QuartzCore

func spin(until done: () -> Bool, timeout: Double) -> Bool {
    let end = Date(timeIntervalSinceNow: timeout)
    while Date() < end {
        if done() { return true }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    return done()
}

private func createMovie(_ url: URL) throws {
    let writer = try AVAssetWriter(url: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
        AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
    ])
    input.expectsMediaDataInRealTime = true
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? VideoError("测试文件无法写入") }
    writer.startSession(atSourceTime: .zero)
    let pool = try PixelPool(width: 1280, height: 720)
    for i in 0..<90 {
        try require(spin(until: { input.isReadyForMoreMediaData }, timeout: 2), "写入超时")
        // A fast release build can outrun the encoder. Keep pool pressure bounded.
        try autoreleasepool {
            var image: CVPixelBuffer?
            let ready = spin(until: {
                guard input.isReadyForMoreMediaData else { return false }
                image = try? testPattern(pool, offset: i*4)
                return image != nil
            }, timeout: 2)
            guard ready, let image else { throw writer.error ?? VideoError("测试编码器未释放缓冲区") }
            try require(adaptor.append(image, withPresentationTime: CMTime(value: Int64(i), timescale: 30)), "编码失败")
        }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    try require(done.wait(timeout: .now() + 5) == .success && writer.status == .completed, "写入失败")
}

func checkMedia() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("P5Cast-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("静音运动图.mov")
    try createMovie(url)
    let movie = MovieSource(url: url)
    movie.player.isMuted = true
    movie.player.play()
    var picture: VideoFrame?
    try require(spin(until: { picture = movie.poll(); return picture != nil }, timeout: 6), "无法播放有效文件")
    try require(picture?.width == 1280 && picture?.height == 720, "文件尺寸错误")
    movie.player.pause()
    let t = movie.position
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12))
    try require(abs(movie.position - t) < 0.05, "暂停后继续走时")
    var seekComplete = false
    movie.seek(1.6) { seekComplete = true }
    try require(spin(until: { seekComplete && abs(movie.position - 1.6) < 0.08 }, timeout: 4), "定位不准确")
    movie.player.play()
    try require(spin(until: { (movie.poll()?.time.seconds ?? 0) > 1.5 }, timeout: 4), "跳转后未取到新帧")
    movie.stop()
    let broken = MovieSource(url: dir.appendingPathComponent("missing.mp4"))
    broken.player.isMuted = true
    broken.player.play()
    try require(spin(until: { broken.failure != nil }, timeout: 5), "无效文件未报告错误")
    broken.stop()
    print("AVFoundation · silent H.264 playback 1280×720 · pause · seek 1.6 s · resume · invalid URL OK")
}

func checkCard(_ name: String) throws {
    guard let device = CaptureSource.devices.first(where: { $0.localizedName == name }),
          let mode = CaptureSource.modes(device).first(where: { $0.width == 2560 && $0.height == 1440 && abs($0.fps-60)<1 })
    else { throw VideoError("没有匹配的 1440p60 设备") }
    let flow = VideoFlow()
    let capture = CaptureSource()
    var failure: String?
    capture.start(device, mode: mode, audio: nil, receive: { frame in
        flow.submit(frame, options: FlowOptions(fps: mode.fps, mode: .game, displayHz: 60))
    }, error: { failure = $0 })
    defer { capture.stop(); capture.waitUntilStopped() }
    if LatencyProbe.enabled {
        try checkOffscreenLatency(flow, failure: { failure })
        return
    }
    let start = CACurrentMediaTime()
    var originals = 0, inserted = 0
    while CACurrentMediaTime()-start < 8 && failure == nil {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        while let frame = flow.frames.pop() {
            if frame.generated { inserted += 1 } else { originals += 1 }
        }
    }
    if let failure { throw VideoError(failure) }
    let r = flow.metrics.snapshot()
    print("Capture", name, r.width, r.height, "input/s", r.input, "inserted/s", r.generated,
          "totals", originals, inserted, "backlog drops", r.skipped, r.warning)
    try require(r.width == mode.width && r.height == mode.height && inserted > 60 && r.input > 49, "未达到 1440p60 采集与插帧条件")
}

// End this measurement at actual GPU completion. It deliberately omits the
// compositor, drawable queue and panel, and never increments presented FPS.
private func checkOffscreenLatency(_ flow: VideoFlow, failure: () -> String?) throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw VideoError("Metal 不可用") }
    let renderer = try Renderer(device: device)
    var effects = Effects(sharpen: 0.18, fxaa: true)
    if let grade = ProcessInfo.processInfo.environment["VEYRA_TEST_GRADE"] {
        let values = grade.split(separator: ",").compactMap { Float($0) }
        if values.count == 3 && values.allSatisfy({ $0.isFinite }) {
            (effects.exposure, effects.contrast, effects.saturation) = (values[0], values[1], values[2])
        }
    }
    let duration = CommandLine.arguments.contains("--soak") ? 45.0 : 12.0
    let start = CACurrentMediaTime() + 3
    var baseline: Int?
    var rows = [String]()
    var inserts = 0
    while CACurrentMediaTime() < start + duration {
        if let error = failure() { throw VideoError(error) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
        while let frame = flow.frames.pop(livePair: true) {
            try autoreleasepool {
                guard let trace = frame.trace, let command = renderer.queue.makeCommandBuffer() else {
                    throw VideoError("缺少采集时间戳或 GPU 命令")
                }
                let output = try renderer.encode(frame, effects: effects, target: (3840,2160), command: command)
                try require(frame.displayWidth == 2560 && frame.displayHeight == 1440 &&
                            output.picture.width == 3840 && output.picture.height == 2160 && renderer.usingSpatial,
                            "实卡离屏检查未使用 1440p 输入和 4K MetalFX 输出")
                command.commit()
                command.waitUntilCompleted()
                if let error = command.error { throw error }
                guard trace.arrival >= start && trace.arrival < start + duration else { return }
                if baseline == nil { baseline = flow.frames.dropped + flow.metrics.snapshot().skipped }
                if frame.generated { inserts += 1 }
                let times = [trace.pts, trace.latest, trace.arrival, trace.ready, command.gpuEndTime]
                try require(command.gpuEndTime >= trace.ready, "GPU 完成时钟无效")
                rows.append("UHD," + times.map { String($0) }.joined(separator: ",") + (frame.generated ? ",1" : ",0"))
            }
        }
    }
    let stats = flow.metrics.snapshot()
    let drops = flow.frames.dropped + stats.skipped - (baseline ?? 0)
    print("UHD,pts,latest,arrival,ready,gpu_end,mid")
    for row in rows { print(row) }
    print("Offscreen 3840x2160 · MetalFX · GPU completed", rows.count, "· inserted", inserts, "· drops", drops, "· no presentation", stats.warning)
    try require(stats.warning.isEmpty && Double(rows.count) > duration * 58 && Double(inserts) > duration * 29,
                "离屏采集或插帧速率不足")
}

func checkDemo() throws {
    let scene = try DemoScene()
    let a = try scene.image(0)
    let b = try scene.image(10)
    func fingerprint(_ pixel: CVPixelBuffer) -> (Int, Int) {
        CVPixelBufferLockBaseAddress(pixel, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pixel,0)!.assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRowOfPlane(pixel,0)
        var sum = 0, light = 0
        for row in stride(from: 0, to: CVPixelBufferGetHeight(pixel), by: 3) {
            for col in stride(from: 0, to: CVPixelBufferGetWidth(pixel), by: 4) {
                let value = Int(y[pitch*row+col])
                sum += value * (col % 79)
                if value > 120 { light += 1 }
            }
        }
        return (sum,light)
    }
    let first = fingerprint(a.buffer), second = fingerprint(b.buffer)
    try require(a.width == 1920 && a.height == 1080 && first.0 != second.0 && first.1 > 2000, "演示画面未运动或电平异常")
    try require(abs(b.time.seconds - 1.0/3) < 0.0001, "演示时间戳错误")
    print("Demo · NV12 1920×1080 at 30 fps · distinct frames OK")
}

func checkSession() throws {
    let state = Session()
    state.startDemo(play: true)
    try require(spin(until: { state.flow.metrics.snapshot().inserted > 3 }, timeout: 6), "演示未插帧")
    state.togglePlay()
    try require(!state.playing, "暂停无效")
    try checkColorSession(state)
    let old = state.flow
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Veyra-" + UUID().uuidString + ".mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try createMovie(url)
    state.open(url, muted: true)
    try require(old !== state.flow && state.kind == .file, "切源没有隔离旧队列")
    try require(spin(until: { state.pollMovie(); return state.flow.frames.pop() != nil }, timeout: 6), "窗口未接到文件帧")
    state.seek(1.25)
    try require(abs(state.position - 1.25) < 0.01, "首次刷新前跳转误回到开头")
    try require(spin(until: { state.pollMovie(); return (state.flow.frames.pop()?.time.seconds ?? 0) >= 1.2 }, timeout: 4), "定位后出现旧帧")
    state.stop()
    try require(state.kind == .idle && state.flow.frames.pop() == nil, "停止后混入残帧")
    state.open(url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString), muted: true)
    try require(spin(until: { state.refresh(); return state.error != nil }, timeout: 4), "文件错误未到达界面")
    state.startDemo(play: false)
    try require(state.error == nil && state.kind == .demo, "异常后未能恢复")
    state.stop()
    print("Video session · pause, source isolation, seek, stop, error recovery OK")
}
