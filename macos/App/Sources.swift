import AVFoundation
import CoreMedia
import QuartzCore
import VeyraCore

final class MovieSource {
    let player: AVPlayer
    private let item: AVPlayerItem
    private let output: AVPlayerItemVideoOutput
    private var metadata: Task<Void, Never>?
    private(set) var fps = 30.0
    private(set) var rotation = 0
    private(set) var mirrored = false
    private var invalid: String?
    private var seeking = false
    private var seekID = 0
    private var ended = false
    private var token: NSObjectProtocol?
    var duration: Double { item.duration.seconds.isFinite ? max(0, item.duration.seconds) : 0 }
    var position: Double { player.currentTime().seconds.isFinite ? max(0, player.currentTime().seconds) : 0 }
    var isEnded: Bool { ended }
    var failure: String? {
        if let invalid { return invalid }
        return item.status == .failed ? item.error?.localizedDescription ?? "无法读取视频" : nil
    }
    init(url: URL) {
        let asset = AVURLAsset(url: url)
        item = AVPlayerItem(asset: asset)
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: videoNV12,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        output.suppressesPlayerRendering = true
        item.add(output)
        player = AVPlayer(playerItem: item)
        token = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.ended = true
        }
        metadata = Task { @MainActor [weak self] in
            do {
                guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                    self?.invalid = "文件中没有视频轨道"
                    return
                }
                let (rate, t) = try await track.load(.nominalFrameRate, .preferredTransform)
                guard !Task.isCancelled else { return }
                if rate > 0 { self?.fps = Double(rate) }
                let reflect = t.a * t.d - t.b * t.c < 0
                self?.mirrored = reflect
                let angle = atan2(t.b, t.a) + (reflect ? .pi : 0)
                self?.rotation = (Int((angle / (.pi/2)).rounded()) + 4) % 4
            } catch { if !Task.isCancelled { self?.invalid = error.localizedDescription } }
        }
    }
    func poll() -> VideoFrame? {
        guard !seeking, item.status == .readyToPlay else { return nil }
        let requested = output.itemTime(forHostTime: CACurrentMediaTime())
        guard requested.isNumeric, output.hasNewPixelBuffer(forItemTime: requested) else { return nil }
        var time = CMTime.invalid
        guard let p = output.copyPixelBuffer(forItemTime: requested, itemTimeForDisplay: &time) else { return nil }
        return VideoFrame(p, time: time.isNumeric ? time : requested)
    }
    func seek(_ time: Double, completion: @escaping () -> Void) {
        ended = false
        seeking = true
        seekID += 1
        let id = seekID
        player.seek(to: CMTime(seconds: max(0,time), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.seekID == id else { return }
                self.seeking = false
                completion()
            }
        }
    }
    func stop() {
        metadata?.cancel()
        if let token { NotificationCenter.default.removeObserver(token); self.token = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
    deinit { stop() }
}

struct CaptureMode: Identifiable {
    let format: AVCaptureDevice.Format
    let duration: CMTime
    let width: Int, height: Int
    var fps: Double { 1 / duration.seconds }
    var id: String { "\(width)×\(height) · \(String(format: "%.2f", fps)) FPS" }
}

final class CaptureSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .sorted { priority($0) < priority($1) }
    }
    private static func priority(_ d: AVCaptureDevice) -> Int {
        if d.localizedName.contains("VS009M1") { return 0 }
        return d.localizedName.localizedCaseInsensitiveContains("virtual") ? 2 : 1
    }
    static var audioDevices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }
    static func modes(_ device: AVCaptureDevice) -> [CaptureMode] {
        var result: [String: CaptureMode] = [:]
        for f in device.formats {
            let dims = f.formatDescription.dimensions
            guard dims.width >= 640 && dims.width <= 4096 && dims.height <= 4096 else { continue }
            for range in f.videoSupportedFrameRateRanges {
                var times = [range.minFrameDuration]
                for n: Int32 in [60, 30] where range.minFrameRate < Double(n) && range.maxFrameRate > Double(n) + 0.1 {
                    times.append(CMTime(value: 1, timescale: n))
                }
                for d in times where d.seconds > 0 && d.seconds.isFinite {
                    let mode = CaptureMode(format: f, duration: d, width: Int(dims.width), height: Int(dims.height))
                    if result[mode.id] == nil || CMFormatDescriptionGetMediaSubType(f.formatDescription) == videoNV12 {
                        result[mode.id] = mode
                    }
                }
            }
        }
        func rank(_ m: CaptureMode) -> Double {
            abs(Double(m.width-2560)) + abs(Double(m.height-1440)) + 24*abs(m.fps-60)
        }
        return result.values.sorted { rank($0) < rank($1) }
    }

    private let capture = AVCaptureSession()
    private static let setupQueue = DispatchQueue(label: "p5cast.capture.setup", qos: .userInitiated)
    private var config: DispatchQueue { Self.setupQueue }
    private let samples = DispatchQueue(label: "p5cast.capture.samples", qos: .userInteractive)
    private let video = AVCaptureVideoDataOutput()
    private var observers = [NSObjectProtocol]()
    private var delivery: ((VideoFrame) -> Void)?
    private let lock = NSLock()
    private var stopped = false
    private var restore: (() -> Void)?
    private var audioPreview: AVCaptureAudioPreviewOutput?

    func start(_ device: AVCaptureDevice, mode: CaptureMode, audio: AVCaptureDevice?,
               receive: @escaping (VideoFrame) -> Void, error report: @escaping (String) -> Void) {
        lock.withLock { delivery = receive }
        func fail(_ message: String) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                report(message)
            }
        }
        config.async { [self] in
            do {
                guard !lock.withLock({ stopped }) else { return }
                guard !device.isInUseByAnotherApplication else { throw VideoError("采集卡正被其他应用使用，释放设备后重试") }
                guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                    throw VideoError("请在系统设置的「隐私与安全性 → 相机」允许 P5 Cast")
                }
                let oldFormat = device.activeFormat
                let oldMinimum = device.activeVideoMinFrameDuration, oldMaximum = device.activeVideoMaxFrameDuration
                let input = try AVCaptureDeviceInput(device: device)
                capture.beginConfiguration()
                do {
                    guard capture.canAddInput(input) else { throw VideoError("无法连接采集卡") }
                    capture.addInput(input)
                    guard capture.canAddOutput(video) else { throw VideoError("无法添加视频输出") }
                    capture.addOutput(video)
                    guard video.availableVideoPixelFormatTypes.contains(videoNV12) else { throw VideoError("当前模式不支持 NV12，请切换采集格式") }
                    // On this card the native 1440p60 buffers are already NV12
                    // IOSurfaces. Re-requesting the same format can buffer a
                    // frame and re-time the stream. Keep conversion elsewhere.
                    let native = device.localizedName == "VS009M1" &&
                        mode.width == 2560 && mode.height == 1440 && abs(mode.fps - 60) < 1 &&
                        CMFormatDescriptionGetMediaSubType(mode.format.formatDescription) == videoNV12
                    if native {
                        video.videoSettings = [:]
                    } else {
                        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: videoNV12,
                                               kCVPixelBufferMetalCompatibilityKey as String: true,
                                               kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
                    }
                    video.alwaysDiscardsLateVideoFrames = true
                    video.setSampleBufferDelegate(self, queue: samples)
                    if let audio {
                        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw VideoError("请先允许音频输入，或选择关闭监听") }
                        let audioIn = try AVCaptureDeviceInput(device: audio)
                        let monitor = AVCaptureAudioPreviewOutput()
                        guard capture.canAddInput(audioIn) else { throw VideoError("所选声音设备不可用") }
                        capture.addInput(audioIn)
                        guard capture.canAddOutput(monitor) else { throw VideoError("无法启动声音监听") }
                        capture.addOutput(monitor)
                        monitor.volume = 0.7
                        audioPreview = monitor
                    }
                    capture.commitConfiguration()
                } catch {
                    capture.commitConfiguration()
                    throw error
                }
                let center = NotificationCenter.default
                observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: .main) { _ in
                    fail("采集卡已断开，重新连接后可再次开始采集")
                })
                observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: capture, queue: .main) { note in
                    fail((note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "采集出错，请重试")
                })
                guard !lock.withLock({ stopped }) else { return }
                // Commit can reapply the macOS preset. Negotiate the device and
                // output connection after committing, then restore both on stop.
                try device.lockForConfiguration()
                restore = {
                    defer { device.unlockForConfiguration() }
                    guard device.isConnected else { return }
                    device.activeFormat = oldFormat
                    if oldMinimum.isNumeric { device.activeVideoMinFrameDuration = oldMinimum }
                    if oldMaximum.isNumeric { device.activeVideoMaxFrameDuration = oldMaximum }
                }
                device.activeFormat = mode.format
                device.activeVideoMinFrameDuration = mode.duration
                device.activeVideoMaxFrameDuration = mode.duration
                if let connection = video.connection(with: .video) {
                    if connection.isVideoMinFrameDurationSupported { connection.videoMinFrameDuration = mode.duration }
                    if connection.isVideoMaxFrameDurationSupported { connection.videoMaxFrameDuration = mode.duration }
                }
                capture.startRunning()
                if !capture.isRunning { fail("未能启动采集，请检查设备占用与连接") }
            } catch { fail(error.localizedDescription) }
        }
    }
    func setMuted(_ muted: Bool) {
        config.async { [weak self] in
            self?.audioPreview?.volume = muted ? 0 : 0.7
        }
    }
    func stop() {
        lock.withLock { stopped = true; delivery = nil }
        config.async { [self] in
            video.setSampleBufferDelegate(nil, queue: nil)
            if capture.isRunning { capture.stopRunning() }
            audioPreview = nil
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            restore?()
            restore = nil
        }
    }
    func waitUntilStopped() { config.sync {} }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = CACurrentMediaTime()
        guard let p = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let handler = lock.withLock { delivery }
        var picture = VideoFrame(p, time: time)
        picture.liveCapture = true
        if let clock = capture.synchronizationClock {
            let host = clock.convertTime(time, to: CMClockGetHostTimeClock()).seconds
            picture.trace = FrameStamp(pts: host, arrival: arrival)
        }
        handler?(picture)
    }
}
