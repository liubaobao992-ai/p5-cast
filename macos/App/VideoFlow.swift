import Foundation
import QuartzCore
import VeyraCore

enum FrameMode: String, CaseIterable {
    case original = "原帧"
    case double = "自动 2×"
    case game = "游戏 30"
}

struct FlowOptions: Equatable {
    var fps: Double
    var mode: FrameMode
    var displayHz: Double
    var half: Bool { mode == .game && (59...61).contains(fps) }
    var rate: Double { half ? fps / 2 : fps }
    var interpolate: Bool { mode != .original && rate >= 15 && rate * 2 <= displayHz + 1.0 }
}

struct Report {
    var input = 0.0, generated = 0.0, submitted = 0.0, presented = 0.0
    var width = 0, height = 0, skipped = 0
    var warning = ""
    var gpuMS = 0.0
    var inserted = 0, displayed = 0, shownInserts = 0
}

final class Metrics {
    private let lock = NSLock()
    private let incoming = EventRate(), inserted = EventRate(), sent = EventRate(), shown = EventRate()
    private var data = Report()
    init() {
        let start = CACurrentMediaTime()
        for r in [incoming, inserted, sent, shown] { r.reset(at: start) }
    }
    func input(_ frame: VideoFrame) {
        lock.withLock {
            data.width = frame.width
            data.height = frame.height
            incoming.mark(at: CACurrentMediaTime())
        }
    }
    func skip() { lock.withLock { data.skipped += 1 } }
    func warn(_ message: String) { lock.withLock { data.warning = message } }
    func generated() { lock.withLock { inserted.mark(at: CACurrentMediaTime()); data.inserted += 1 } }
    func submitted() { lock.withLock { sent.mark(at: CACurrentMediaTime()) } }
    func presented(_ time: Double, generated: Bool) {
        guard time > 0 && time.isFinite else { return }
        lock.withLock {
            shown.mark(at: time)
            data.displayed += 1
            if generated { data.shownInserts += 1 }
        }
    }
    func gpu(_ ms: Double) {
        guard ms > 0 && ms.isFinite else { return }
        lock.withLock { data.gpuMS = data.gpuMS == 0 ? ms : 0.9 * data.gpuMS + 0.1 * ms }
    }
    func snapshot() -> Report {
        lock.withLock {
            let now = CACurrentMediaTime()
            data.input = incoming.value(at: now)
            data.generated = inserted.value(at: now)
            data.submitted = sent.value(at: now)
            data.presented = shown.value(at: now)
            return data
        }
    }
}

final class VideoFlow {
    typealias Factory = (Int, Int) throws -> Interpolation
    let frames = PreviewQueue<VideoFrame>(capacity: 4)
    let metrics = Metrics()
    private let wakeLock = NSLock()
    private var wake: (() -> Void)?
    func onFramesReady(_ callback: (() -> Void)?) {
        wakeLock.withLock { wake = callback }
    }
    private let factory: Factory
    private let worker = DispatchQueue(label: "veyra.video.interpolation", qos: .userInteractive)
    private let slots = DispatchSemaphore(value: 3)
    private var cadence = Cadence()
    private var phaseProbe: CapturePhaseProbe?
    private var phaseUnavailable = false
    private var previous: VideoFrame?
    private var processor: Interpolation?
    private var failed = false
    private var previousOptions: FlowOptions?
    private var activeEpoch: UInt64 = 0

    init(factory: @escaping Factory = { try Interpolation(width: $0, height: $1) }) {
        self.factory = factory
    }
    func reset() {
        frames.reset()
        worker.async { [weak self] in self?.clearHistory() }
    }
    // Drop the transition backlog. Do not interpolate across the gap, but keep
    // the initialized processor for the unchanged capture format.
    func resumeLivePresentation() {
        let epoch = frames.reset()
        worker.async { [weak self] in
            guard let self, self.frames.generation == epoch else { return }
            self.previous = nil
            self.cadence = Cadence()
            self.phaseProbe = nil
            self.activeEpoch = epoch
        }
    }
    private func clearHistory() {
        previous = nil
        cadence = Cadence()
        phaseProbe = nil
        previousOptions = nil
        processor = nil
        failed = false
        metrics.warn("")
    }
    func submit(_ frame: VideoFrame, options: FlowOptions) {
        let epoch = frames.generation
        guard frame.time.seconds.isFinite else { return }
        metrics.input(frame)
        guard slots.wait(timeout: .now()) == .success else { metrics.skip(); return }
        worker.async { [self] in
            defer { slots.signal() }
            guard frames.generation == epoch else { return }
            autoreleasepool {
                if activeEpoch != epoch || previousOptions != options ||
                    (previous.map { $0.width != frame.width || $0.height != frame.height } ?? false) {
                    clearHistory()
                    activeEpoch = epoch
                    previousOptions = options
                }
                let began = CACurrentMediaTime()
                let half = options.half && options.interpolate && !failed
                let due = cadence.accept(frame.time.seconds, fps: options.fps, halfRate: half)
                var advance = false
                if half && frame.liveCapture && !phaseUnavailable {
                    if phaseProbe == nil {
                        phaseProbe = CapturePhaseProbe()
                        phaseUnavailable = phaseProbe == nil
                    }
                    let first = phaseProbe?.prefersCurrent(frame, fps: options.fps) == true
                    if first, !due, let previous,
                       (0.75...1.25).contains((frame.time.seconds-previous.time.seconds)*options.fps) {
                        // This original is already one 60 Hz slot after the prior
                        // output. No room here for a spurious 8 ms midpoint.
                        cadence = Cadence()
                        advance = cadence.accept(frame.time.seconds, fps: options.fps, halfRate: true)
                    }
                }
                guard due || advance else { return }
                if options.interpolate, !advance, !failed, let a = previous,
                   Cadence.canInterpolate(a.time.seconds, frame.time.seconds, fps: options.rate) {
                    do {
                        if processor == nil { processor = try factory(frame.width, frame.height) }
                        if let processor {
                            var mid = try processor.midpoint(a, frame)
                            if let before = a.trace, let after = frame.trace {
                                mid.trace = after.midpoint(after: before)
                                mid.trace?.began = began
                                mid.trace?.ready = CACurrentMediaTime()
                            }
                            if frames.push(mid, generation: epoch) { metrics.generated() }
                        }
                    } catch {
                        failed = true
                        processor = nil
                        metrics.warn("已回退到原帧 · " + error.localizedDescription)
                    }
                }
                previous = frame
                var original = frame
                original.trace?.began = began
                original.trace?.ready = CACurrentMediaTime()
                if frames.push(original, generation: epoch) {
                    let signal = wakeLock.withLock { wake }
                    signal?()
                }
            }
        }
    }
    // Only the offline checks wait for the worker. UI and capture callbacks never do.
    func drain() { worker.sync {} }
}
