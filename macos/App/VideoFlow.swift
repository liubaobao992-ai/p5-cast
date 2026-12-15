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
    var fastLive = false
    var extrapolate = false
    var half: Bool { mode == .game && (59...61).contains(fps) }
    var rate: Double { half ? fps / 2 : fps }
    var interpolate: Bool { mode != .original && rate >= 15 && rate * 2 <= displayHz + 1.0 }
}

struct Report {
    var input = 0.0, generated = 0.0, submitted = 0.0, presented = 0.0
    var width = 0, height = 0, skipped = 0
    var warning = ""
    var gpuMS = 0.0
    var totalMS = 0.0, captureMS = 0.0, processMS = 0.0, presentMS = 0.0
    var outputWidth = 0, outputHeight = 0, drops = 0
    var inserted = 0, displayed = 0, shownInserts = 0
    var generation: GenerationInfo?
}

final class Metrics {
    private let lock = NSLock()
    private let incoming = EventRate(), inserted = EventRate(), sent = EventRate(), shown = EventRate()
    private var data = Report()
    private var generationStart = 0.0
    private var lastGeneratedPresentation = 0.0
    private var presentedObserver: ((Double) -> Void)?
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
    func presented(_ time: Double, sent: Double, generation: GenerationInfo?,
                   totalMS: Double = 0, captureMS: Double = 0,
                   processMS: Double = 0,
                   interpolating: Bool = true) {
        guard time > 0 && time.isFinite else { return }
        var observer: ((Double) -> Void)?
        lock.withLock {
            shown.mark(at: time)
            data.displayed += 1
            if let generation {
                data.shownInserts += 1
                // A drawable submitted before a mode change can finish afterwards.
                if sent >= generationStart && time >= lastGeneratedPresentation {
                    data.generation = generation
                    lastGeneratedPresentation = time
                }
            }
            smooth(&data.totalMS, with: totalMS, upperBound: 500)
            smooth(&data.captureMS, with: captureMS, upperBound: 500)
            if generation == nil && !interpolating { data.processMS = 0 }
            else { smooth(&data.processMS, with: processMS, upperBound: 500) }
            smooth(&data.presentMS, with: (time - sent) * 1000, upperBound: 500)
            observer = presentedObserver
        }
        observer?(time)
    }
    func resetLatency() {
        lock.withLock {
            generationStart = CACurrentMediaTime()
            data.generation = nil
            lastGeneratedPresentation = 0
            data.totalMS = 0
            data.captureMS = 0
            data.processMS = 0
            data.presentMS = 0
            data.gpuMS = 0
        }
    }
    private func smooth(_ value: inout Double, with sample: Double, upperBound: Double) {
        guard sample.isFinite, sample > 0, sample < upperBound else { return }
        value = value == 0 ? sample : 0.85 * value + 0.15 * sample
    }
    func output(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        lock.withLock {
            data.outputWidth = width
            data.outputHeight = height
        }
    }
    func setPresentedObserver(_ observer: ((Double) -> Void)?) {
        lock.withLock { presentedObserver = observer }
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
            if now - lastGeneratedPresentation > 1 { data.generation = nil }
            return data
        }
    }
}

final class VideoFlow {
    typealias Factory = (Int, Int, Bool) throws -> Interpolation
    let frames = PreviewQueue<VideoFrame>(capacity: 4)
    let metrics = Metrics()
    private let wakeLock = NSLock()
    private var wake: ((Int) -> Void)?
    func onFramesReady(_ callback: ((Int) -> Void)?) {
        wakeLock.withLock { wake = callback }
    }
    private func signalWake(_ count: Int) {
        let callback = wakeLock.withLock { wake }
        callback?(count)
    }
    private let factory: Factory
    private let worker = DispatchQueue(label: "p5cast.video.interpolation", qos: .userInteractive)
    private let extrapQueue = DispatchQueue(label: "p5cast.video.extrapolation", qos: .userInteractive)
    private let extrapTimerQueue = DispatchQueue(label: "p5cast.video.extrap.timer", qos: .userInteractive)
    private let slots = DispatchSemaphore(value: 3)
    private var cadence = Cadence()
    private var phaseProbe: CapturePhaseProbe?
    private var phaseUnavailable = false
    private var previous: VideoFrame?
    private var processor: Interpolation?
    private var extrapolator: Extrapolator?
    private var failed = false
    private var previousOptions: FlowOptions?
    private var activeEpoch: UInt64 = 0
    private let resetLock = NSLock()
    private var softResetEpoch: UInt64 = 0
    private let extrapLock = NSLock()
    private var extrapFailed = false
    private var extrapSeq: UInt64 = 0
    private var pendingExtrap: (frame: VideoFrame, epoch: UInt64, seq: UInt64)?
    private var releaseWhenReady: (epoch: UInt64, seq: UInt64)?
    private var extrapTimer: DispatchSourceTimer?

    init(factory: @escaping Factory = { try Interpolation(width: $0, height: $1, fastLive: $2) }) {
        self.factory = factory
    }
    func reset() {
        frames.reset()
        cancelPendingExtrapolation()
        worker.async { [weak self] in self?.clearHistory() }
    }
    // Drop the transition backlog. Do not interpolate across the gap, but keep
    // the initialized processor for the unchanged capture format.
    func resumeLivePresentation() {
        let epoch = resetLock.withLock {
            let next = frames.reset()
            softResetEpoch = next
            return next
        }
        cancelPendingExtrapolation()
        worker.async { [weak self] in
            guard let self, self.frames.generation == epoch, self.activeEpoch != epoch else { return }
            self.softClearHistory()
            self.activeEpoch = epoch
        }
    }
    private func cancelPendingExtrapolation() {
        extrapLock.withLock {
            extrapSeq &+= 1
            pendingExtrap = nil
            releaseWhenReady = nil
            extrapTimer?.cancel()
            extrapTimer = nil
        }
    }
    private func releasePendingExtrapolation(epoch: UInt64, expectedSeq: UInt64? = nil) {
        var readyFrame: VideoFrame?
        extrapLock.withLock {
            guard frames.generation == epoch else { return }
            if let expectedSeq, extrapSeq != expectedSeq { return }
            extrapTimer?.cancel()
            extrapTimer = nil
            if let pending = pendingExtrap, pending.epoch == epoch,
               expectedSeq == nil || pending.seq == expectedSeq {
                pendingExtrap = nil
                releaseWhenReady = nil
                readyFrame = pending.frame
            } else if extrapSeq > 0 {
                releaseWhenReady = (epoch, extrapSeq)
            }
        }
        if let readyFrame, frames.push(readyFrame, generation: epoch) {
            metrics.generated()
            signalWake(1)
        }
    }
    private func scheduleExtrapolationFallback(epoch: UInt64, seq: UInt64, delaySeconds: Double) {
        let clamped = max(0.004, min(0.040, delaySeconds))
        let timer = DispatchSource.makeTimerSource(queue: extrapTimerQueue)
        timer.schedule(deadline: .now() + clamped, leeway: .microseconds(250))
        timer.setEventHandler { [weak self] in
            self?.releasePendingExtrapolation(epoch: epoch, expectedSeq: seq)
        }
        extrapLock.withLock {
            extrapTimer?.cancel()
            if frames.generation == epoch && extrapSeq == seq {
                extrapTimer = timer
                timer.resume()
            } else {
                timer.cancel()
            }
        }
    }
    private func softClearHistory() {
        previous = nil
        cadence = Cadence()
        phaseProbe?.reset()
        cancelPendingExtrapolation()
        extrapQueue.async { [weak self] in self?.extrapolator?.reset() }
    }
    private func clearHistory() {
        softClearHistory()
        previousOptions = nil
        processor = nil
        failed = false
        extrapLock.withLock { extrapFailed = false }
        extrapQueue.async { [weak self] in self?.extrapolator = nil }
        metrics.resetLatency()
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
                    let soft = activeEpoch != epoch &&
                        resetLock.withLock({ softResetEpoch == epoch }) &&
                        previousOptions == options &&
                        (previous.map { $0.width == frame.width && $0.height == frame.height } ?? true)
                    if soft { softClearHistory() } else { clearHistory() }
                    activeEpoch = epoch
                    previousOptions = options
                }
                let began = CACurrentMediaTime()
                let useExtrapolate = options.extrapolate && options.interpolate && !extrapLock.withLock({ extrapFailed })
                let half = options.half && options.interpolate && (!failed || useExtrapolate)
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
                if !(due || advance) {
                    // In 60 Hz capture extrapolation mode, the intermediate transport
                    // slot acts as an exact 60 Hz clock tick to release F+0.5!
                    if useExtrapolate {
                        releasePendingExtrapolation(epoch: epoch)
                    }
                    return
                }
                if useExtrapolate {
                    cancelPendingExtrapolation()
                    let prev = previous
                    previous = frame
                    var original = frame
                    original.trace?.began = began
                    original.trace?.ready = CACurrentMediaTime()
                    if frames.push(original, generation: epoch) {
                        signalWake(1)
                    }
                    if !advance, let a = prev,
                       Cadence.canInterpolate(a.time.seconds, frame.time.seconds, fps: options.rate) {
                        let seq = extrapLock.withLock { () -> UInt64 in
                            extrapSeq &+= 1
                            return extrapSeq
                        }
                        let delay = half ? (1.12 / options.fps) : (0.5 / options.rate)
                        scheduleExtrapolationFallback(epoch: epoch, seq: seq, delaySeconds: delay)
                        let runExtrapolation: () -> Void = { [weak self] in
                            guard let self else { return }
                            guard self.frames.generation == epoch,
                                  self.extrapLock.withLock({ self.extrapSeq == seq }) else { return }
                            autoreleasepool {
                                let exBegan = CACurrentMediaTime()
                                do {
                                    if self.extrapolator == nil ||
                                        self.extrapolator?.width != frame.width ||
                                        self.extrapolator?.height != frame.height {
                                        self.extrapolator = try Extrapolator(width: frame.width, height: frame.height)
                                    }
                                    guard let engine = self.extrapolator else { return }
                                    var ext = try engine.extrapolate(a, frame)
                                    let exReady = CACurrentMediaTime()
                                    if let before = a.trace, let after = frame.trace {
                                        ext.trace = after.extrapolated(after: before)
                                        ext.trace?.began = exBegan
                                        ext.trace?.ready = exReady
                                    }
                                    var shouldEmitNow = false
                                    self.extrapLock.withLock {
                                        guard self.frames.generation == epoch && self.extrapSeq == seq else { return }
                                        if self.releaseWhenReady?.epoch == epoch && self.releaseWhenReady?.seq == seq {
                                            self.releaseWhenReady = nil
                                            shouldEmitNow = true
                                        } else {
                                            self.pendingExtrap = (ext, epoch, seq)
                                        }
                                    }
                                    if shouldEmitNow, self.frames.push(ext, generation: epoch) {
                                        self.metrics.generated()
                                        self.signalWake(1)
                                    }
                                } catch {
                                    self.extrapLock.withLock { self.extrapFailed = true }
                                    self.extrapolator = nil
                                    self.metrics.warn("外推不可用 · " + error.localizedDescription)
                                }
                            }
                        }
                        // Defer live extrapolation briefly so the original frame's GPU render
                        // submits uncontested before the optical flow pass runs.
                        if frame.liveCapture {
                            extrapQueue.asyncAfter(deadline: .now() + 0.0008, execute: runExtrapolation)
                        } else {
                            extrapQueue.async(execute: runExtrapolation)
                        }
                    }
                    return
                }
                var pushedMid = false
                if options.interpolate, !advance, !failed, let a = previous,
                   Cadence.canInterpolate(a.time.seconds, frame.time.seconds, fps: options.rate) {
                    do {
                        if processor == nil {
                            processor = try factory(frame.width, frame.height, frame.liveCapture && options.fastLive)
                        }
                        if let processor {
                            var mid = try processor.midpoint(a, frame)
                            if let before = a.trace, let after = frame.trace {
                                mid.trace = after.midpoint(after: before)
                                mid.trace?.began = began
                                mid.trace?.ready = CACurrentMediaTime()
                            }
                            if frames.push(mid, generation: epoch) {
                                metrics.generated()
                                pushedMid = true
                            }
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
                    signalWake(pushedMid ? 2 : 1)
                }
            }
        }
    }
    // Only the offline checks wait for the worker. UI and capture callbacks never do.
    func drain() {
        worker.sync {}
        extrapQueue.sync {}
    }
    func flushPendingExtrapolation() {
        drain()
        releasePendingExtrapolation(epoch: frames.generation)
    }
}
