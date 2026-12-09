import AppKit
import MetalKit

/// Runs with a real NSWindow and drawable callbacks. Success requires live
/// presentation of both original and generated frames in the measured interval.
final class WindowCheck {
    private let state: Session
    private let window: NSWindow
    private let card: Bool
    init(_ model: Session, window: NSWindow, card: Bool) {
        self.state = model
        self.window = window
        self.card = card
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
        guard let view = findPreview(window.contentView) else { finish(false,"Metal preview missing"); return }
        record("drawable \(view.drawableSize) @ \(state.displayHz) Hz")
        if card {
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
        record("fullscreen drawable \(size) · \(state.spatialNote) · buffer count \(drawableCount)")
        if card && CommandLine.arguments.contains("--uhd") && state.spatialNote != "MetalFX · 3840×2160" {
            finish(false,"expected actual 4K MetalFX output, got " + state.spatialNote); return
        }
        let flow = state.flow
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
            let good = state.error == nil && after.warning.isEmpty && fps > 50 && inserted > 20 &&
                state.flow === flow && size == view.drawableSize && window.styleMask.contains(.fullScreen)
            // Allow callbacks for the final submitted drawables before leaving fullscreen.
            DispatchQueue.main.asyncAfter(deadline: .now()+0.25) { [self] in window.toggleFullScreen(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now()+1.55) { [self] in
                let traced = !LatencyProbe.enabled || LatencyProbe.shared.report(start: begin, end: end)
                let passed = good && traced && !window.styleMask.contains(.fullScreen)
                finish(passed, passed ? "real drawable check OK" : "check failed")
            }
        }
    }
    private func findPreview(_ v: NSView?) -> MTKView? {
        if let v = v as? MTKView { return v }
        for child in v?.subviews ?? [] { if let result = findPreview(child) { return result } }
        return nil
    }
}
