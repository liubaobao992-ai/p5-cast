import SwiftUI
import MetalKit
import VeyraCore

struct Preview: NSViewRepresentable {
    @ObservedObject var session: Session
    func makeCoordinator() -> Presenter { Presenter(session) }
    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.autoResizeDrawable = true
        view.wantsLayer = true
        view.layer?.isOpaque = true
        view.preferredFramesPerSecond = Int(session.displayHz.rounded())
        view.delegate = context.coordinator
        view.setAccessibilityLabel("视频预览")
        return view
    }
    func updateNSView(_ view: MTKView, context: Context) {
        let rate = DisplayTiming.drawRate(hz: session.displayHz, source: session.options.rate, doubling: session.options.interpolate)
        if view.preferredFramesPerSecond != rate { view.preferredFramesPerSecond = rate }
        context.coordinator.configure(view)
    }
}

final class Presenter: NSObject, MTKViewDelegate {
    private let state: Session
    private var renderer: Renderer?
    private weak var previousSource: VideoFlow?
    private var last: VideoFrame?
    private var lastSettings: Effects?
    private var sizeChanged = true
    private var lastOrientation = (0,false)
    // Populated by the window acceptance test only. Check actual textures.
    var verifySize: CGSize?
    private(set) var checkedFrames = 0
    private(set) var badSizes = 0
    private(set) var fastFrames = 0
    private(set) var originalFrames = 0
    private(set) var copiedFrames = 0
    private let gpuSlots = DispatchSemaphore(value: 3)

    private weak var drivenFlow: VideoFlow?
    init(_ state: Session) { self.state = state }

    private func updateCanvas(_ view: MTKView) {
        guard let window = view.window else { return }
        let copyOutput = state.kind == .card && state.fullscreen && state.fullscreenMode == .uhd &&
            state.effects.spatial && !state.effects.compare && !state.effects.bypass
        let framebufferOnly = !copyOutput
        if view.framebufferOnly != framebufferOnly { view.framebufferOnly = framebufferOnly }
        let pixels = view.convertToBacking(view.bounds).size
        guard pixels.width > 1 && pixels.height > 1 else { return }
        if state.kind == .card && state.fullscreen, let screen = window.screen,
           let target = LiveCanvas.fullscreenSize(points: screen.frame.size, backingScale: screen.backingScaleFactor,
                                                  mode: state.fullscreenMode) {
            if view.autoResizeDrawable { view.autoResizeDrawable = false }
            if view.drawableSize != target { view.drawableSize = target }
        } else if !view.autoResizeDrawable {
            view.autoResizeDrawable = true
            view.drawableSize = pixels
        }
    }
    // For a live pair the camera already supplies the clock. Don't wait
    // for another display-link callback after the interpolation completes.
    func configure(_ view: MTKView) {
        updateCanvas(view)
        let options = state.options
        let direct = DisplayTiming.directLive(live: state.kind == .card, rate: options.rate,
                                              doubling: options.interpolate, hz: state.displayHz)
        let flow = direct ? state.flow : nil
        guard drivenFlow !== flow || view.isPaused != direct else { return }
        drivenFlow?.onFramesReady(nil)
        drivenFlow = flow
        view.isPaused = direct
        if let flow {
            flow.onFramesReady { [weak self, weak view, weak flow] count in
                DispatchQueue.main.async {
                    guard let self, let view, let flow, self.drivenFlow === flow,
                          self.state.flow === flow, view.isPaused else { return }
                    for _ in 0..<max(1, count) {
                        view.draw()
                    }
                }
            }
        }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { sizeChanged = true }
    func draw(in view: MTKView) {
        autoreleasepool {
            // Retire the windowed drawables during the system animation.
            // Capture and VT continue, and resumeLivePresentation drops the
            // transition backlog before normal fullscreen drawing resumes.
            if state.enteringLiveFullscreen && state.kind == .card { return }
            if state.fullscreen || !view.autoResizeDrawable { updateCanvas(view) }
            guard state.kind != .idle, view.drawableSize.width > 1, view.drawableSize.height > 1 else {
                last = nil
                return
            }
            let flow = state.flow
            if previousSource !== flow {
                previousSource = flow
                last = nil
                sizeChanged = true
            }
            state.pollMovie()
            let effects = state.effects, orientation = state.orientation
            let liveCard = state.kind == .card
            let liveInterpolate = liveCard && state.options.interpolate
            let liveExtrapolate = liveInterpolate && state.options.extrapolate
            let pairedCapture = liveInterpolate && !state.options.extrapolate
            // Keep the layer's third drawable available. A separate 60 Hz
            // display can hold both front and pending surfaces for scanout.
            // With only two, nextDrawable may block for two refreshes.
            let next = flow.frames.pop(livePair: pairedCapture, liveSingle: liveCard && !pairedCapture)
            let drawTime = CACurrentMediaTime()
            guard let frame = next ?? last,
                  next != nil || sizeChanged || lastSettings != effects || lastOrientation != orientation
            else { return }
            guard gpuSlots.wait(timeout: .now()) == .success else { flow.metrics.skip(); return }
            var submitted = false
            defer { if !submitted { gpuSlots.signal() } }
            do {
                if renderer == nil, let device = view.device { renderer = try Renderer(device: device) }
                guard let renderer, let command = renderer.queue.makeCommandBuffer() else { return }
                // For live capture, prepare GPU compute/MetalFX work before
                // requesting a drawable so a busy display cannot delay encoding.
                let rotated = !orientation.0.isMultiple(of: 2)
                let iw = Double(frame.displayWidth), ih = Double(frame.displayHeight)
                let expected = view.drawableSize
                var earlyTarget: (Int, Int)?
                var prepared: RenderResult?
                if liveCard && !rotated && expected.width > 1 && expected.height > 1 {
                    let ratio = min(expected.width / iw, expected.height / ih)
                    let ew = max(1, Int((iw * ratio).rounded())), eh = max(1, Int((ih * ratio).rounded()))
                    earlyTarget = (ew, eh)
                    prepared = try renderer.encode(frame, effects: effects, target: (ew, eh), command: command)
                }
                guard let drawable = view.currentDrawable else {
                    if next != nil { flow.metrics.skip() }
                    return
                }
                let sw = Double(drawable.texture.width), sh = Double(drawable.texture.height)
                let ratio = rotated ? min(sh/iw, sw/ih) : min(sw/iw, sh/ih)
                let tw = max(1,Int((iw*ratio).rounded())), th = max(1,Int((ih*ratio).rounded()))
                let dw = Double(rotated ? th : tw), dh = Double(rotated ? tw : th)
                let reused = earlyTarget.map { $0.0 == tw && $0.1 == th } == true ? prepared : nil
                let output = try reused ?? renderer.encode(frame, effects: effects, target: (tw,th), command: command)
                let copied = !view.framebufferOnly && renderer.usingSpatial && !effects.compare &&
                    orientation.0 == 0 && !orientation.1 &&
                    renderer.copyFullscreen(output.picture, to: drawable.texture, command: command)
                if let expected = verifySize, next != nil {
                    checkedFrames += 1
                    if copied { copiedFrames += 1 }
                    if frame.generated && ((frame.width == 2560 && frame.height == 1440) ||
                                           (frame.width == 1280 && frame.height == 720 && frame.detailReferences != nil)) {
                        fastFrames += 1
                    } else if !frame.generated && frame.width == 2560 && frame.height == 1440 {
                        originalFrames += 1
                    }
                    if drawable.texture.width != Int(expected.width) || drawable.texture.height != Int(expected.height)
                        || output.picture.width != Int(expected.width) || output.picture.height != Int(expected.height) {
                        badSizes += 1
                    }
                }
                if !copied {
                    guard let renderPass = view.currentRenderPassDescriptor else {
                        if next != nil { flow.metrics.skip() }
                        return
                    }
                    renderPass.colorAttachments[0].loadAction = (dw == sw && dh == sh) ? .dontCare : .clear
                    guard let enc = command.makeRenderCommandEncoder(descriptor: renderPass) else { throw VideoError("无法呈现画面") }
                    enc.setRenderPipelineState(renderer.screen)
                    enc.setViewport(MTLViewport(originX: floor((sw-dw)/2),originY: floor((sh-dh)/2),width: dw,height: dh,znear: 0,zfar: 1))
                    let comparing = effects.compare && !effects.bypass
                    enc.setFragmentTexture(output.picture, index: 0)
                    enc.setFragmentTexture(comparing ? output.original : output.picture, index: 1)
                    var params = SIMD4<Float>(comparing ? 0.5 : 0,
                                              Float(1/dw), Float(orientation.0), orientation.1 ? 1 : 0)
                    enc.setFragmentBytes(&params, length: MemoryLayout.size(ofValue: params), index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                }
                let metrics = flow.metrics
                if let next {
                    let generation = next.generation
                    let inserted = generation != nil
                    let interpolating = state.options.interpolate
                    let stamp = next.trace
                    let sent = CACurrentMediaTime()
                    drawable.addPresentedHandler { drawable in
                        let shown = drawable.presentedTime
                        var totalMS = 0.0
                        var captureMS = 0.0
                        var processMS = 0.0
                        if let stamp {
                            totalMS = (shown - stamp.pts) * 1000
                            captureMS = (stamp.arrival - stamp.latest) * 1000
                            processMS = inserted && stamp.ready > stamp.began ? (stamp.ready - stamp.began) * 1000 : 0
                        }
                        metrics.presented(shown, sent: sent, generation: generation, totalMS: totalMS,
                                          captureMS: captureMS, processMS: processMS,
                                          interpolating: interpolating)
                        if LatencyProbe.enabled, let stamp {
                            LatencyProbe.shared.add(Observation(trace: stamp, inserted: inserted, draw: drawTime, sent: sent, shown: shown))
                        }
                    }
                    metrics.submitted()
                }
                command.addCompletedHandler { [gpuSlots] cmd in
                    gpuSlots.signal()
                    if let error = cmd.error { metrics.warn(error.localizedDescription) }
                    else { metrics.gpu((cmd.gpuEndTime-cmd.gpuStartTime)*1000) }
                }
                if !liveExtrapolate, let duration = DisplayTiming.minimumPresentationDuration(
                    live: state.kind == .card, rate: state.options.rate,
                    doubling: state.options.interpolate, hz: state.displayHz) {
                    command.present(drawable, afterMinimumDuration: duration)
                } else {
                    command.present(drawable)
                }
                command.commit()
                submitted = true
                metrics.output(width: tw, height: th)
                let note = renderer.usingDownscale ? "Lanczos · \(tw)×\(th)" :
                    (renderer.usingSpatial ? "MetalFX · \(tw)×\(th)" :
                    (renderer.spatialFailed ? "MetalFX 不可用，已使用普通缩放" : "Metal · \(tw)×\(th)"))
                if state.spatialNote != note {
                    DispatchQueue.main.async { [weak state] in
                        if state?.flow === flow { state?.spatialNote = note }
                    }
                }
                last = frame
                lastSettings = effects
                lastOrientation = orientation
                sizeChanged = false
            } catch {
                DispatchQueue.main.async { [weak state] in if state?.flow === flow { state?.fail(error.localizedDescription) } }
            }
        }
    }
}
