import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers
import VeyraCore

enum InputKind { case idle, demo, file, card }

enum VeyraLaunch {
    private static let automationFlags: Set<String> = [
        "--self-test", "--window-test", "--live-test", "--uhd", "--qhd", "--hz120", "--demo",
        "--media-test", "--card-test", "--benchmark", "--soak", "--latency"
    ]
    static let isAutomation = CommandLine.arguments.dropFirst().contains { automationFlags.contains($0) }
}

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
    private let queue = DispatchQueue(label: "p5cast.demo", qos: .userInitiated)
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
    private enum PreferenceKey {
        static let showStats = "p5cast.showStats"
        static let inspector = "p5cast.inspector"
        static let fullscreenMode = "p5cast.captureFullscreenMode.v2"
        static let qhdFullscreen = "p5cast.qhdFullscreen"
        static let lowLatencyExtrapolation = "p5cast.lowLatencyExtrapolation"
        static let exposure = "p5cast.effects.exposure"
        static let contrast = "p5cast.effects.contrast"
        static let saturation = "p5cast.effects.saturation"
        static let denoise = "p5cast.effects.denoise"
        static let sharpen = "p5cast.effects.sharpen"
        static let fxaa = "p5cast.effects.fxaa"
        static let spatial = "p5cast.effects.spatial"
        static let lastCaptureDeviceID = "p5cast.lastCaptureDeviceID"
        static let lastCaptureFormatID = "p5cast.lastCaptureFormatID"
        static let lastCaptureAudioID = "p5cast.lastCaptureAudioID"
        static let gameChoices = "p5cast.gameChoices"
    }

    private static let defaultEffects = Effects(sharpen: 0.18, fxaa: true)
    private static var preferenceStore: UserDefaults? {
        guard !VeyraLaunch.isAutomation else { return nil }
        return UserDefaults.standard
    }
    private static func storedBool(_ key: String, fallback: Bool) -> Bool {
        guard let defaults = preferenceStore, defaults.object(forKey: key) != nil else { return fallback }
        return defaults.bool(forKey: key)
    }
    private static func storedFloat(_ key: String, fallback: Float) -> Float {
        guard let defaults = preferenceStore, let value = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return value.floatValue
    }
    private static func storedString(_ key: String) -> String? {
        preferenceStore?.string(forKey: key)
    }
    private static func loadEffects() -> Effects {
        var value = defaultEffects
        value.exposure = storedFloat(PreferenceKey.exposure, fallback: value.exposure)
        value.contrast = storedFloat(PreferenceKey.contrast, fallback: value.contrast)
        value.saturation = storedFloat(PreferenceKey.saturation, fallback: value.saturation)
        value.denoise = storedFloat(PreferenceKey.denoise, fallback: value.denoise)
        value.sharpen = storedFloat(PreferenceKey.sharpen, fallback: value.sharpen)
        value.fxaa = storedBool(PreferenceKey.fxaa, fallback: value.fxaa)
        value.spatial = storedBool(PreferenceKey.spatial, fallback: value.spatial)
        // Compare and bypass are deliberately session-only switches.
        value.compare = false
        value.bypass = false
        return value
    }
    private static func loadGameChoices() -> [String: Bool] {
        guard let data = preferenceStore?.data(forKey: PreferenceKey.gameChoices),
              let choices = try? JSONDecoder().decode([String: Bool].self, from: data) else { return [:] }
        return choices
    }
    private func persist(_ key: String, _ value: Any) {
        Self.preferenceStore?.set(value, forKey: key)
    }
    private func persistEffects() {
        guard let defaults = Self.preferenceStore else { return }
        defaults.set(effects.exposure, forKey: PreferenceKey.exposure)
        defaults.set(effects.contrast, forKey: PreferenceKey.contrast)
        defaults.set(effects.saturation, forKey: PreferenceKey.saturation)
        defaults.set(effects.denoise, forKey: PreferenceKey.denoise)
        defaults.set(effects.sharpen, forKey: PreferenceKey.sharpen)
        defaults.set(effects.fxaa, forKey: PreferenceKey.fxaa)
        defaults.set(effects.spatial, forKey: PreferenceKey.spatial)
    }
    private func persistCaptureSelection() {
        guard let defaults = Self.preferenceStore else { return }
        defaults.set(lastCaptureDeviceID, forKey: PreferenceKey.lastCaptureDeviceID)
        defaults.set(lastCaptureFormatID, forKey: PreferenceKey.lastCaptureFormatID)
        if let lastCaptureAudioID { defaults.set(lastCaptureAudioID, forKey: PreferenceKey.lastCaptureAudioID) }
        else { defaults.removeObject(forKey: PreferenceKey.lastCaptureAudioID) }
    }
    private func persistGameChoices() {
        guard let defaults = Self.preferenceStore,
              let data = try? JSONEncoder().encode(gameChoices) else { return }
        defaults.set(data, forKey: PreferenceKey.gameChoices)
    }

    @Published var kind: InputKind = .idle { didSet { updateActivity() } }
    @Published var title = "未选择来源"
    @Published var playing = false { didSet { updateActivity() } }
    @Published var mode: FrameMode = .double { didSet { if oldValue != mode { configure() } } }
    @Published var effects = Session.loadEffects() {
        didSet {
            if effects.compare != oldValue.compare || effects.bypass != oldValue.bypass { configure() }
            persistEffects()
        }
    }
    @Published var inspector = Session.storedBool(PreferenceKey.inspector, fallback: true) {
        didSet { if oldValue != inspector { persist(PreferenceKey.inspector, inspector) } }
    }
    @Published var showDevices = false
    var enteringLiveFullscreen = false
    @Published var fullscreen = false { didSet { if oldValue != fullscreen { configure() } } }
    private static func loadFullscreenMode() -> CaptureFullscreenMode {
        let args = CommandLine.arguments
        if args.contains("--qhd") || args.contains("--hz120") { return .qhd }
        if args.contains("--uhd") { return .uhd }
        return .preferred(stored: storedString(PreferenceKey.fullscreenMode),
                          legacyQHD: preferenceStore?.object(forKey: PreferenceKey.qhdFullscreen) as? Bool)
    }
    @Published var fullscreenMode = Session.loadFullscreenMode() {
        didSet {
            guard oldValue != fullscreenMode else { return }
            configure()
            persist(PreferenceKey.fullscreenMode, fullscreenMode.rawValue)
        }
    }
    @Published var lowLatencyExtrapolation = Session.storedBool(PreferenceKey.lowLatencyExtrapolation, fallback: true) {
        didSet {
            guard oldValue != lowLatencyExtrapolation else { return }
            configure()
            persist(PreferenceKey.lowLatencyExtrapolation, lowLatencyExtrapolation)
        }
    }
    // Default only the known PS5 capture device to the 30-in-60 preset.
    // Honour explicit choices for the lifetime of this window.
    var gameChoices: [String: Bool] = Session.loadGameChoices()
    var lastCaptureDeviceID = Session.storedString(PreferenceKey.lastCaptureDeviceID) ?? ""
    var lastCaptureFormatID = Session.storedString(PreferenceKey.lastCaptureFormatID) ?? ""
    var lastCaptureAudioID: String? = Session.storedString(PreferenceKey.lastCaptureAudioID)
    func prefersGame30(for name: String, fps: Double) -> Bool {
        fullscreenMode.lowLatency && name == "VS009M1" && (59...61).contains(fps)
    }
    @Published var error: String?
    @Published var report = Report()
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var muted = false
    @Published var cardHasAudio = false
    @Published var spatialNote = ""
    @Published var loading = false
    @Published var displayHz = 60.0
    @Published var fps = 30.0
    @Published var showStats = Session.storedBool(PreferenceKey.showStats, fallback: true) {
        didSet { if oldValue != showStats { persist(PreferenceKey.showStats, showStats) } }
    }
    var orientation: (Int,Bool) { (movie?.rotation ?? 0, movie?.mirrored ?? false) }
    var flow: VideoFlow { port.flow }
    var options: FlowOptions {
        let activeMode = effects.bypass || effects.compare ? .original : mode
        return FlowOptions(
            fps: fps,
            mode: activeMode,
            displayHz: displayHz,
            fastLive: kind == .card && fullscreen && fullscreenMode.lowLatency && activeMode == .game,
            extrapolate: kind == .card && lowLatencyExtrapolation && activeMode != .original
        )
    }
    weak var window: NSWindow?
    private var port = InputPort()
    private var demo: DemoFeed?
    private var movie: MovieSource?
    private var card: CaptureSource?
    private var activity: NSObjectProtocol?
    private var lastCapture: (deviceID: String, formatID: String, audioID: String?, mode: FrameMode)?
    private var openedAt = 0.0
    private var requestID = 0
    private var didReachEnd = false
    var canPlay: Bool { kind == .file || kind == .demo }
    var isPreviewing: Bool { kind != .idle }
    var canReconnectCard: Bool { lastCapture != nil }
    var stageText: String {
        if effects.bypass { return "原始画面" }
        if effects.compare { return "左侧原图，右侧增强 · 对照时暂停插帧" }
        if !report.warning.isEmpty { return report.warning }
        if mode == .original { return "按输入帧率显示" }
        if !options.interpolate { return "输入已接近屏幕刷新率，保留原帧" }
        if options.extrapolate {
            return String(format: "原生外推 · %.1f → %.1f FPS", options.rate, options.rate * 2)
        }
        return String(format: "%.1f → %.1f FPS", options.rate, options.rate * 2)
    }
    private func configure() {
        port.configure(options, active: playing || kind == .card)
    }
    private func updateActivity() {
        let needsActivity = kind == .card || playing
        if needsActivity {
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated, .latencyCritical],
                reason: "P5 Cast 实时低延迟视频预览"
            )
        } else if let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }
    func setGameChoice(_ value: Bool, for deviceID: String) {
        gameChoices[deviceID] = value
        persistGameChoices()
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
        guard kind == .file || (kind == .card && cardHasAudio) else { return }
        muted.toggle()
        movie?.player.isMuted = muted
        if kind == .card { card?.setMuted(muted) }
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
        report.drops = flow.frames.dropped + report.skipped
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
        muted = false
        cardHasAudio = audio != nil
        let id = requestID
        configure()
        func authorize(_ type: AVMediaType, _ next: @escaping () -> Void) {
            let result: (Bool) -> Void = { [weak self] ok in
                guard let self, self.requestID == id else { return }
                if ok { next() }
                else { self.fail(type == .video ? "请在系统设置的「隐私与安全性 → 相机」允许 P5 Cast" : "音频输入未获授权，请关闭监听或在系统设置允许麦克风") }
            }
            if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
                AVCaptureDevice.requestAccess(for: type) { ok in DispatchQueue.main.async { result(ok) } }
            } else { result(AVCaptureDevice.authorizationStatus(for: type) == .authorized) }
        }
        let start = { [weak self] in
            guard let self, self.requestID == id else { return }
            let source = CaptureSource()
            self.card = source
            self.lastCapture = (deviceID: device.uniqueID, formatID: selected.id,
                                audioID: audio?.uniqueID, mode: self.mode)
            self.lastCaptureDeviceID = device.uniqueID
            self.lastCaptureFormatID = selected.id
            self.lastCaptureAudioID = audio?.uniqueID
            self.persistCaptureSelection()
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
    func reconnectCard() {
        guard let saved = lastCapture else {
            showDevices = true
            return
        }
        guard let device = CaptureSource.devices.first(where: { $0.uniqueID == saved.deviceID }),
              let selected = CaptureSource.modes(device).first(where: { $0.id == saved.formatID }) else {
            showDevices = true
            return
        }
        let audio: AVCaptureDevice?
        if let audioID = saved.audioID {
            guard let selectedAudio = CaptureSource.audioDevices.first(where: { $0.uniqueID == audioID }) else {
                showDevices = true
                return
            }
            audio = selectedAudio
        } else {
            audio = nil
        }
        showDevices = false
        mode = saved.mode
        effects.bypass = false
        effects.compare = false
        capture(device, mode: selected, audio: audio)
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
        cardHasAudio = false
        muted = false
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
    deinit {
        if let token = activity { ProcessInfo.processInfo.endActivity(token) }
    }
}
