import AppKit
import MetalKit

/// Runs with a real NSWindow and drawable callbacks. Success requires live
/// presentation of both original and generated frames in the measured interval.
final class WindowCheck {
    private let state: Session
    private let window: NSWindow
    private let card: Bool
    private let hz120: Bool
    private let pacingLock = NSLock()
    private var pacingTimes = [Double]()
    init(_ model: Session, window: NSWindow, card: Bool) {
        self.state = model
        self.window = window
        self.card = card
        self.hz120 = CommandLine.arguments.contains("--hz120")
    }
    private func record(_ message: String) {
        print("Window · " + message)
        fflush(stdout)
    }
    private func finish(_ success: Bool, _ detail: String) {
        record(detail)
        state.stop(wait: true)
        fflush(stdout)
        exit(success ? 0 : 1)
    }
    func start() {
        let qhd = CommandLine.arguments.contains("--qhd")
        let uhd = CommandLine.arguments.contains("--uhd")
        guard !(hz120 && (qhd || uhd)) else {
            finish(false, "--hz120 cannot be combined with --qhd or --uhd")
            return
        }
        guard let view = findPreview(window.contentView) else { finish(false,"Metal preview missing"); return }
        record("drawable \(view.drawableSize) @ \(state.displayHz) Hz")
        if card {
            if hz120 {
                guard let screen = window.screen,
                      screen.maximumFramesPerSecond >= 120,
                      state.displayHz >= 119 else {
                    finish(false, "120 Hz screen unavailable · screen \(window.screen?.maximumFramesPerSecond ?? 0) Hz · state \(state.displayHz) Hz")
                    return
                }
                record("120 Hz screen verified · \(state.displayHz) Hz")
            }
            guard let device = CaptureSource.devices.first(where: { $0.localizedName == "VS009M1" }),
                  let mode = CaptureSource.modes(device).first(where: { $0.width == 2560 && $0.height == 1440 && abs($0.fps-60)<1 })
            else { finish(false, "VS009M1 1440p60 unavailable"); return }
            if let grade = ProcessInfo.processInfo.environment["VEYRA_TEST_GRADE"] {
                let values = grade.split(separator: ",").compactMap { Float($0) }
                if values.count == 3 && values.allSatisfy({ $0.isFinite }) {
                    state.effects.exposure = values[0]
                    state.effects.contrast = values[1]
                    state.effects.saturation = values[2]
                }
            }
            record("Device \(device.localizedName) · \(state.effects)")
            if qhd || uhd {
                let level = uhd ? "4K" : "2K"
                guard state.prefersGame30(for: device.localizedName, fps: mode.fps),
                      state.fullscreenMode == (uhd ? .uhd : .qhd),
                      let menu = NSApp.mainMenu?.items.compactMap({ $0.submenu }).first(where: { $0.title == "显示" }),
                      let item = menu.item(withTitle: "采集卡 \(level) 低延迟全屏"), item.state == .on,
                      item.keyEquivalent == (uhd ? "4" : "2"), item.keyEquivalentModifierMask == [.command,.option],
                      !state.prefersGame30(for: device.localizedName, fps: 30),
                      !state.prefersGame30(for: "Other", fps: 60)
                else { finish(false, "\(level) menu or VS009M1 preset missing"); return }
                record("\(level) menu and 30 fps preset verified")
            }
            state.mode = .game
            state.capture(device, mode: mode, audio: nil)
        } else {
            state.startDemo(play: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+3) { [self] in
            if let error = state.error { finish(false,error); return }
            guard state.flow.metrics.snapshot().displayed > 0 else { finish(false,"no presented frames"); return }
            if !card {
                window.setContentSize(NSSize(width: 940, height: 580))
                state.effects.compare = true
                state.effects.exposure = 0.25
            }
            DispatchQueue.main.asyncAfter(deadline: .now()+1.2) { [self] in
                if !card {
                    guard state.flow.metrics.snapshot().generated < 3 else { finish(false,"comparison did not suspend FG"); return }
                    state.effects.compare = false
                    state.togglePlay()
                    state.togglePlay()
                }
                if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                DispatchQueue.main.asyncAfter(deadline: .now()+3.5) { [self] in measure(view) }
            }
        }
    }
    private func measure(_ view: MTKView) {
        guard window.styleMask.contains(.fullScreen) else { finish(false, "fullscreen failed"); return }
        let size = view.drawableSize
        if CommandLine.arguments.contains("--uhd") && (size.width < 3840 || size.height < 2160) {
            finish(false, "requested UHD test landed on \(size)")
            return
        }
        let drawableCount = (view.layer as? CAMetalLayer)?.maximumDrawableCount ?? 0
        let nativeSize = view.convertToBacking(view.bounds).size
        if hz120 && size != nativeSize {
            finish(false, "120 Hz native drawable mismatch, got \(size), backing \(nativeSize)")
            return
        }
        if hz120 {
            record("fullscreen drawable \(size) · \(state.spatialNote) · display \(state.displayHz) Hz · fastLive \(state.options.fastLive) · buffer count \(drawableCount)")
        } else {
            record("fullscreen drawable \(size) · \(state.spatialNote) · buffer count \(drawableCount)")
        }
        let uhd = card && CommandLine.arguments.contains("--uhd")
        if uhd && (!state.options.fastLive || state.spatialNote != "MetalFX · 3840×2160" || size != CGSize(width:3840,height:2160)) {
            finish(false,"expected actual 4K MetalFX output, got " + state.spatialNote); return
        }
        let qhd = card && CommandLine.arguments.contains("--qhd")
        if qhd && (!state.options.fastLive || size != CGSize(width: 2560, height: 1440) || state.spatialNote != "Metal · 2560×1440") {
            finish(false, "QHD output mismatch, got \(size) \(state.spatialNote)"); return
        }
        let presenter = view.delegate as? Presenter
        if hz120 || qhd || (card && CommandLine.arguments.contains("--uhd")) {
            guard let presenter, (view.layer as? CAMetalLayer)?.displaySyncEnabled == true else {
                finish(false,"missing presenter or vertical sync"); return
            }
            presenter.verifySize = size
            record("backing \(view.convertToBacking(view.bounds).size) · sync on")
        }
        let flow = state.flow
        if hz120 {
            pacingTimes.removeAll(keepingCapacity: true)
            flow.metrics.setPresentedObserver { [weak self] time in
                guard let self else { return }
                self.pacingLock.withLock { self.pacingTimes.append(time) }
            }
        }
        let before = flow.metrics.snapshot()
        let previousDrops = flow.frames.dropped + before.skipped
        let begin = CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + (CommandLine.arguments.contains("--soak") ? 45.0 : 12.0)) { [self] in
            let end = CACurrentMediaTime()
            let seconds = end-begin
            let after = flow.metrics.snapshot()
            let fps = Double(after.displayed-before.displayed)/seconds
            let inserted = Double(after.shownInserts-before.shownInserts)/seconds
            record(String(format: "%d×%d · %.3f s · input %.1f · submitted %.1f · presented %.2f · inserted presented %.2f · GPU %.2f ms · interval drops %d · %@",
                after.width, after.height, seconds, after.input, after.submitted, fps, inserted, after.gpuMS,
                flow.frames.dropped + after.skipped - previousDrops, after.warning))
            if hz120 {
                flow.metrics.setPresentedObserver(nil)
            }
            if let presenter, presenter.verifySize != nil {
                presenter.verifySize = nil
                record("checked textures \(presenter.checkedFrames) · wrong sizes \(presenter.badSizes)")
                record("checked intermediate sources \(presenter.fastFrames) · checked original sources \(presenter.originalFrames)")
                if uhd {
                    record("4K one-to-one drawable copies \(presenter.copiedFrames)")
                    guard presenter.copiedFrames > 0 && presenter.copiedFrames == presenter.checkedFrames else {
                        finish(false,"4K pixel copy did not cover the full measurement"); return
                    }
                }
                guard presenter.badSizes == 0 else { finish(false,"output size mismatch"); return }
                if hz120 && (!state.options.fastLive || presenter.fastFrames + presenter.originalFrames != presenter.checkedFrames) {
                    finish(false,"wrong 120 Hz fastLive/source-size configuration"); return
                }
                if (uhd || qhd) && presenter.fastFrames + presenter.originalFrames != presenter.checkedFrames {
                    finish(false,"wrong QHD source size or missing luma references"); return
                }
            }
            let fixedLiveRate = uhd || qhd || hz120
            let rateOK = fixedLiveRate ? (59...61).contains(fps) && (29.5...30.5).contains(inserted) : fps > 50 && inserted > 20
            let pacingOK = hz120 ? recordPacing(begin: begin, end: end) : true
            let good = state.error == nil && after.warning.isEmpty && rateOK &&
                pacingOK &&
                state.flow === flow && size == view.drawableSize && window.styleMask.contains(.fullScreen)
            // Allow callbacks for the final submitted drawables before leaving fullscreen.
            DispatchQueue.main.asyncAfter(deadline: .now()+0.25) { [self] in window.toggleFullScreen(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now()+1.55) { [self] in
                let traced = !LatencyProbe.enabled || LatencyProbe.shared.report(start: begin, end: end)
                let restored = !(qhd || uhd || hz120) || (view.autoResizeDrawable && view.drawableSize == view.convertToBacking(view.bounds).size)
                if qhd || uhd || hz120 { record("window restored \(restored) · \(view.drawableSize)") }
                let passed = good && traced && restored && !window.styleMask.contains(.fullScreen)
                finish(passed, passed ? "real drawable check OK" : "check failed")
            }
        }
    }
    private func recordPacing(begin: Double, end: Double) -> Bool {
        let times = pacingLock.withLock { pacingTimes.filter { $0 >= begin && $0 <= end } }
        let intervals = zip(times, times.dropFirst()).map { ($1 - $0) * 1000 }
            .filter { $0.isFinite && $0 >= 0 }
        let inBand = intervals.filter { (15.0...18.4).contains($0) }.count
        let short = intervals.filter { $0 < 12.0 }.count
        let long = intervals.filter { $0 > 20.0 }.count
        let sorted = intervals.sorted()
        let minValue = sorted.first ?? 0
        let maxValue = sorted.last ?? 0
        let p50 = sorted.isEmpty ? 0 : sorted[(sorted.count - 1) / 2]
        let percentage = intervals.isEmpty ? 0 : 100 * Double(inBand) / Double(intervals.count)
        record(String(format: "Pacing · intervals %d · in 15.0–18.4 ms: %d (%.1f%%) · <12 ms: %d · >20 ms: %d · min %.2f · p50 %.2f · max %.2f", intervals.count, inBand, percentage, short, long, minValue, p50, maxValue))
        return percentage >= 95.0 && short == 0
    }
    private func findPreview(_ v: NSView?) -> MTKView? {
        if let v = v as? MTKView { return v }
        for child in v?.subviews ?? [] { if let result = findPreview(child) { return result } }
        return nil
    }
}
