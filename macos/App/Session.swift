import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

enum InputKind { case idle, demo, file, card }

/// Capture callbacks do not depend on the main thread or on SwiftUI updates.
private final class InputPort {
    let flow = VideoFlow()
    private let lock = NSLock()
    private var options = FlowOptions(fps: 30, mode: .double, displayHz: 60)
    private var enabled = true
    func configure(_ new: FlowOptions, active: Bool) {
        lock.withLock {
            if new != options || enabled != active { flow.reset() }
            enabled = active
            options = new
        }
    }
    func deliver(_ frame: VideoFrame) {
        lock.withLock { if enabled { flow.submit(frame, options: options) } }
    }
}

private final class DemoFeed {
    private let queue = DispatchQueue(label: "veyra.demo", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var scene: DemoScene?
    private var index: Int64 = 0
    private let port: InputPort
    private let failure: (String) -> Void
    init(_ port: InputPort, failure: @escaping (String) -> Void) {
        self.port = port
        self.failure = failure
    }
    func run(_ playing: Bool, poster: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            if playing {
                let source = DispatchSource.makeTimerSource(queue: self.queue)
                source.schedule(deadline: .now(), repeating: .nanoseconds(33_333_333), leeway: .microseconds(250))
                source.setEventHandler { [weak self] in self?.render() }
                self.timer = source
                source.resume()
            } else if poster { self.render() }
        }
    }
    private func render() {
        autoreleasepool {
            do {
                if scene == nil { scene = try DemoScene() }
                if let frame = try scene?.image(index) { port.deliver(frame) }
                index += 1
            } catch {
                timer?.cancel()
                DispatchQueue.main.async { [failure] in failure(error.localizedDescription) }
            }
        }
    }
    deinit { timer?.cancel() }
}

final class Session: ObservableObject {
    @Published var kind: InputKind = .idle
    @Published var title = "未选择来源"
    @Published var playing = false
    @Published var mode: FrameMode = .double { didSet { if oldValue != mode { configure() } } }
    @Published var effects = Effects(sharpen: 0.18, fxaa: true) {
        didSet {
            if effects.compare != oldValue.compare || effects.bypass != oldValue.bypass { configure() }
        }
    }
    @Published var inspector = true
    @Published var showDevices = false
    @Published var fullscreen = false
    @Published var error: String?
    @Published var report = Report()
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var muted = false
    @Published var spatialNote = ""
    @Published var loading = false
    @Published var displayHz = 60.0
    @Published var fps = 30.0
    @Published var showStats = true
    var orientation: (Int,Bool) { (movie?.rotation ?? 0, movie?.mirrored ?? false) }
    var flow: VideoFlow { port.flow }
    var options: FlowOptions {
        FlowOptions(fps: fps, mode: effects.bypass || effects.compare ? .original : mode, displayHz: displayHz)
    }
    weak var window: NSWindow?
    private var port = InputPort()
    private var demo: DemoFeed?
    private var movie: MovieSource?
    private var card: CaptureSource?
    private var openedAt = 0.0
    private var requestID = 0
    private var didReachEnd = false
    var canPlay: Bool { kind == .file || kind == .demo }
    var isPreviewing: Bool { kind != .idle }
    var stageText: String {
        if effects.bypass { return "原始画面" }
        if effects.compare { return "左侧原图，右侧增强 · 对照时暂停插帧" }
        if !report.warning.isEmpty { return report.warning }
        if mode == .original { return "按输入帧率显示" }
        if !options.interpolate { return "输入已接近屏幕刷新率，保留原帧" }
        return String(format: "%.1f → %.1f FPS", options.rate, options.rate * 2)
    }
    private func configure() {
        port.configure(options, active: playing || kind == .card)
    }
    func setRefresh(_ hz: Double) {
        guard hz >= 20, abs(hz-displayHz) > 0.2 else { return }
        displayHz = hz
        configure()
    }
    func startDemo(play: Bool) {
        stop()
        error = nil
        kind = .demo
        title = "山谷日落"
        fps = 30
        playing = play
        loading = true
        port.configure(options, active: true)
        let id = requestID
        demo = DemoFeed(port) { [weak self] message in
            if self?.requestID == id { self?.fail(message) }
        }
        demo?.run(play, poster: true)
    }
    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { [weak self] result in
            if result == .OK, let url = panel.url { self?.open(url) }
        }
    }
    func open(_ url: URL, muted: Bool = false) {
        stop()
        error = nil
        title = url.lastPathComponent
        kind = .file
        fps = 30
        playing = true
        loading = true
        self.muted = muted
        let source = MovieSource(url: url)
        source.player.isMuted = muted
        movie = source
        configure()
        source.player.play()
    }
    func toggleMute() {
        muted.toggle()
        movie?.player.isMuted = muted
    }
    func pollMovie() {
        guard let movie else { return }
        if abs(fps-movie.fps) > 0.01 { fps = movie.fps; configure() }
        if let picture = movie.poll() {
            if playing { port.deliver(picture) }
            else { flow.frames.push(picture, generation: flow.frames.generation) }
        }
    }
    func refresh() {
        if let message = movie?.failure { fail(message); return }
        if let movie {
            duration = movie.duration
            position = movie.position
            if movie.isEnded && !didReachEnd {
                didReachEnd = true
                playing = false
            }
        }
        report = flow.metrics.snapshot()
        if report.width > 0 && loading { loading = false }
        if loading && CACurrentMediaTime() - openedAt > 12 {
            fail(kind == .card ? "未收到视频，请检查采集卡和 HDMI 信号" : "未能读取画面，请重新打开或更换视频")
        }
    }
    func seek(_ time: Double) {
        guard let movie else { return }
        flow.reset()
        didReachEnd = false
        let length = movie.duration
        position = length > 0 ? min(max(0, time),max(0,length-0.01)) : max(0,time)
        movie.seek(position) { [weak self, weak movie] in
            if self?.playing == true { movie?.player.play() }
        }
    }
    func togglePlay() {
        guard canPlay else { return }
        playing.toggle()
        configure()
        if let movie {
            if playing && didReachEnd { seek(0) }
            else if playing { movie.player.play() }
            else { movie.player.pause() }
        }
        demo?.run(playing)
    }
    func capture(_ device: AVCaptureDevice, mode selected: CaptureMode, audio: AVCaptureDevice?) {
        stop()
        error = nil
        title = device.localizedName
        kind = .card
        fps = selected.fps
        loading = true
        let id = requestID
        configure()
        func authorize(_ type: AVMediaType, _ next: @escaping () -> Void) {
            let result: (Bool) -> Void = { [weak self] ok in
                guard let self, self.requestID == id else { return }
                if ok { next() }
                else { self.fail(type == .video ? "请在系统设置的「隐私与安全性 → 相机」允许 Veyra" : "音频输入未获授权，请关闭监听或在系统设置允许麦克风") }
            }
            if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
                AVCaptureDevice.requestAccess(for: type) { ok in DispatchQueue.main.async { result(ok) } }
            } else { result(AVCaptureDevice.authorizationStatus(for: type) == .authorized) }
        }
        let start = { [weak self] in
            guard let self, self.requestID == id else { return }
            let source = CaptureSource()
            self.card = source
            self.openedAt = CACurrentMediaTime()
            source.start(device, mode: selected, audio: audio, receive: self.port.deliver) { [weak self] message in
                if self?.requestID == id { self?.fail(message) }
            }
        }
        openedAt = .infinity
        authorize(.video) {
            if audio != nil { authorize(.audio, start) } else { start() }
        }
    }
    func fail(_ message: String) { stop(); error = message }
    func stop(wait: Bool = false) {
        requestID += 1
        port.configure(options, active: false)
        port = InputPort()
        demo = nil
        movie?.stop()
        movie = nil
        card?.stop()
        if wait { card?.waitUntilStopped() }
        card = nil
        kind = .idle
        loading = false
        playing = false
        title = "未选择来源"
        report = Report()
        position = 0
        duration = 0
        spatialNote = ""
        didReachEnd = false
        openedAt = CACurrentMediaTime()
    }
}
