import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers
import VeyraCore

enum InputKind { case idle, demo, file, card }
enum InspectorPage: String, CaseIterable {
    case quality = "画质", color = "调色", looks = "LUT"
}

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
        static let policeSubtitles = "p5cast.policeSubtitles"
        static let radioPosition = "p5cast.radioPosition"
        static let inspector = "p5cast.inspector"
        static let fullscreenMode = "p5cast.captureFullscreenMode.v3"
        static let qhdFullscreen = "p5cast.qhdFullscreen"
        static let lowLatencyExtrapolation = "p5cast.lowLatencyExtrapolation"
        static let inspectorPage = "p5cast.inspectorPage"
        static let lut = "p5cast.effects.lut"
        static let lutEnabled = "p5cast.effects.lutEnabled"
        static let fxaa = "p5cast.effects.fxaa"
        static let spatial = "p5cast.effects.spatial"
        static let lastCaptureDeviceID = "p5cast.lastCaptureDeviceID"
        static let lastCaptureFormatID = "p5cast.lastCaptureFormatID"
        static let lastCaptureAudioID = "p5cast.lastCaptureAudioID"
        static let gameChoices = "p5cast.gameChoices"
    }

    private static let defaultEffects = Effects(sharpen: 0.18, fxaa: true)
    private static let effectValues: [(String, WritableKeyPath<Effects, Float>, ClosedRange<Float>)] = [
        ("exposure", \.exposure, -2...2), ("contrast", \.contrast, 0.5...2),
        ("saturation", \.saturation, 0...2), ("shadows", \.shadows, -1...1),
        ("highlights", \.highlights, -1...1), ("midtones", \.midtones, -1...1),
        ("temperature", \.temperature, -1...1), ("tint", \.tint, -1...1),
        ("vibrance", \.vibrance, -1...1), ("denoise", \.denoise, 0...1),
        ("sharpen", \.sharpen, 0...1), ("lutStrength", \.lutStrength, 0...1)
    ]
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
        for (name, path, range) in effectValues {
            let saved = storedFloat("p5cast.effects." + name, fallback: value[keyPath: path])
            if range.contains(saved) { value[keyPath: path] = saved }
        }
        value.lutEnabled = storedBool(PreferenceKey.lutEnabled, fallback: true)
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
    private func persistEffects(previous: Effects) {
        guard let defaults = Self.preferenceStore else { return }
        for (name, path, _) in Self.effectValues where effects[keyPath: path] != previous[keyPath: path] {
            defaults.set(effects[keyPath: path], forKey: "p5cast.effects." + name)
        }
        if effects.fxaa != previous.fxaa { defaults.set(effects.fxaa, forKey: PreferenceKey.fxaa) }
        if effects.spatial != previous.spatial { defaults.set(effects.spatial, forKey: PreferenceKey.spatial) }
        if effects.lutEnabled != previous.lutEnabled { defaults.set(effects.lutEnabled, forKey: PreferenceKey.lutEnabled) }
        if effects.lut !== previous.lut { defaults.set(effects.lut?.name, forKey: PreferenceKey.lut) }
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
            persistEffects(previous: oldValue)
        }
    }
    @Published var inspectorPage = InspectorPage(rawValue: Session.storedString(PreferenceKey.inspectorPage) ?? "") ?? .color {
        didSet { persist(PreferenceKey.inspectorPage, inspectorPage.rawValue) }
    }
    @Published private(set) var customLUTs: [URL] = []
    @Published private(set) var loadingLUT = false
    @Published var lutError: String?
    private let library: CubeLibrary
    private let lutQueue = DispatchQueue(label: "p5cast.lut.import", qos: .userInitiated)
    private var lutRequest = 0

    init() {
        let fm = FileManager.default
        let folder = VeyraLaunch.isAutomation
            ? fm.temporaryDirectory.appendingPathComponent("P5Cast-Tests-" + UUID().uuidString)
            : fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("P5 Cast/LUTs")
        library = CubeLibrary(directory: folder)
        customLUTs = library.files()
        guard let name = Self.storedString(PreferenceKey.lut) else { return }
        if let preset = FilmLook(rawValue: name) {
            effects.lut = preset.cube
        } else if let url = customLUTs.first(where: { $0.lastPathComponent == name }) {
            loadLUT(url, restoring: true)
        } else {
            lutError = "找不到上次使用的 LUT，请重新导入。"
        }
    }

    func showLooks() {
        inspector = true
        inspectorPage = .looks
    }

    func chooseLUT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导入 LUT"
        panel.message = "选择用于 SDR 画面的 3D .cube 文件。"
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.loadLUT(url, importing: true) }
        }
    }

    func selectLook(_ table: ColorCube?) {
        lutRequest &+= 1
        loadingLUT = false
        lutError = nil
        var next = effects
        next.lut = table
        next.lutEnabled = true
        if table == nil || next.lutStrength == 0 { next.lutStrength = 1 }
        if table != nil { next.bypass = false }
        else { Self.preferenceStore?.removeObject(forKey: PreferenceKey.lut) }
        effects = next
    }

    func loadLUT(_ url: URL, importing: Bool = false, restoring: Bool = false) {
        if !restoring { showLooks() }
        lutRequest &+= 1
        let request = lutRequest
        lutError = nil
        loadingLUT = true
        lutQueue.async { [weak self, library] in
            let result = Result { try library.load(url, importing: importing) }
            let files = library.files()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.customLUTs = files
                guard self.lutRequest == request else { return }
                self.loadingLUT = false
                switch result {
                case .success(let cube):
                    if restoring { self.effects.lut = cube }
                    else { self.selectLook(cube) }
                case .failure(let error):
                    self.lutError = error.localizedDescription
                }
            }
        }
    }

    func resetColor() {
        var next = effects
        next.exposure = 0
        next.contrast = 1
        next.shadows = 0
        next.midtones = 0
        next.highlights = 0
        next.saturation = 1
        next.temperature = 0
        next.tint = 0
        next.vibrance = 0
        effects = next
    }

    func resetAll() {
        selectLook(nil)
        effects = Effects()
        mode = .original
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
    @Published private(set) var policeSubtitles = Session.storedBool(PreferenceKey.policeSubtitles, fallback: false)
    @Published var positioningRadio = false
    @Published var radioPosition = RadioPosition(saved: Session.preferenceStore?.array(forKey: PreferenceKey.radioPosition) as? [Double]) {
        didSet {
            if oldValue != radioPosition { persist(PreferenceKey.radioPosition, radioPosition.saved) }
        }
    }
    @Published private(set) var radioCaptions: [RadioCaption] = []
    @Published private(set) var radioNotice = ""
    private var radio: PoliceRadio?
    private var noticeDeadline = 0.0

    func toggleRadio() {
        policeSubtitles.toggle()
        persist(PreferenceKey.policeSubtitles, policeSubtitles)
        if policeSubtitles {
            if kind == .card {
                startRadio()
            } else {
                showRadioNotice("已开启警频中文字幕，开始采集后生效")
            }
        } else {
            stopRadio()
            showRadioNotice("警频中文字幕已关闭")
        }
    }

    private func showRadioNotice(_ message: String, seconds: Double = 2.5) {
        radioNotice = message
        noticeDeadline = CACurrentMediaTime() + seconds
    }

    private func startRadio() {
        guard policeSubtitles, card != nil, radio == nil else { return }
        showRadioNotice("正在加载警频字幕…", seconds: 45)
        let receiver = PoliceRadio { [weak self] sender, event in
            guard let self, self.radio === sender else { return }
            switch event {
            case .listening(let name):
                self.showRadioNotice("警频中文字幕已开启 · \(name)")
            case .silent:
                self.showRadioNotice("暂未检测到游戏声音，请检查 PS5 的 HDMI 音频输出", seconds: 5)
            case .captions(let captions):
                if self.radioCaptions != captions { self.radioCaptions = captions }
                if !captions.isEmpty { self.radioNotice = "" }
            case .failed(let message):
                self.stopRadio()
                self.policeSubtitles = false
                self.persist(PreferenceKey.policeSubtitles, false)
                self.showRadioNotice(message, seconds: 7)
            }
        }
        radio = receiver
        receiver.start(videoName: title, audioID: lastCaptureAudioID)
    }

    private func stopRadio() {
        positioningRadio = false
        radio?.stop()
        radio = nil
        radioCaptions = []
        radioNotice = ""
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
        if kind == .card {
            guard let generation = report.generation else {
                return report.displayed == 0 ? "等待补帧" : "当前显示原帧"
            }
            let method = generation.method == .extrapolation ? "外推" : "插帧"
            return String(format: "%@ · %.1f → %.1f FPS", method, options.rate, options.rate * 2)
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
        if url.pathExtension.lowercased() == "cube" {
            loadLUT(url, importing: true)
            return
        }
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
        let now = CACurrentMediaTime()
        if !radioNotice.isEmpty && now >= noticeDeadline { radioNotice = "" }
        if radioCaptions.contains(where: { $0.expires <= now }) {
            radioCaptions.removeAll { $0.expires <= now }
        }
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
            self.startRadio()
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
        stopRadio()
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
        if VeyraLaunch.isAutomation { try? FileManager.default.removeItem(at: library.directory) }
        if let token = activity { ProcessInfo.processInfo.endActivity(token) }
    }
}
