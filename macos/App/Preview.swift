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
    private let gpuSlots = DispatchSemaphore(value: 3)

    private weak var drivenFlow: VideoFlow?
    init(_ state: Session) { self.state = state }

    // For a live pair the camera already supplies the clock. Don't wait
    // for another display-link callback after the interpolation completes.
    func configure(_ view: MTKView) {
        let options = state.options
        let direct = DisplayTiming.lowDelay(live: state.kind == .card, rate: options.rate,
                                            doubling: options.interpolate, hz: state.displayHz)
        let flow = direct ? state.flow : nil
        guard drivenFlow !== flow || view.isPaused != direct else { return }
        drivenFlow?.onFramesReady(nil)
        drivenFlow = flow
        view.isPaused = direct
        if let flow {
            flow.onFramesReady { [weak self, weak view, weak flow] in
                DispatchQueue.main.async {
                    guard let self, let view, let flow, self.drivenFlow === flow,
                          self.state.flow === flow, view.isPaused else { return }
                    view.draw()
                    view.draw()
                }
            }
        }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { sizeChanged = true }
    func draw(in view: MTKView) {
        autoreleasepool {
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
            let pairedCapture = state.kind == .card && state.options.interpolate
            let lowDelay = DisplayTiming.lowDelay(live: state.kind == .card, rate: state.options.rate,
                                                   doubling: state.options.interpolate, hz: state.displayHz)
            if let layer = view.layer as? CAMetalLayer {
                let count = lowDelay ? 2 : 3
                if layer.maximumDrawableCount != count { layer.maximumDrawableCount = count }
            }
            let next = flow.frames.pop(livePair: pairedCapture)
            let drawTime = CACurrentMediaTime()
            guard let frame = next ?? last,
                  next != nil || sizeChanged || lastSettings != effects || lastOrientation != orientation
            else { return }
            guard gpuSlots.wait(timeout: .now()) == .success else { flow.metrics.skip(); return }
            var submitted = false
            defer { if !submitted { gpuSlots.signal() } }
            do {
                if renderer == nil, let device = view.device { renderer = try Renderer(device: device) }
                guard let renderer, let command = renderer.queue.makeCommandBuffer(),
                      let renderPass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
                let sw = Double(drawable.texture.width), sh = Double(drawable.texture.height)
                let rotated = !orientation.0.isMultiple(of: 2)
                let iw = Double(frame.displayWidth), ih = Double(frame.displayHeight)
                let ratio = rotated ? min(sh/iw, sw/ih) : min(sw/iw, sh/ih)
                let tw = max(1,Int((iw*ratio).rounded())), th = max(1,Int((ih*ratio).rounded()))
                let dw = Double(rotated ? th : tw), dh = Double(rotated ? tw : th)
                let output = try renderer.encode(frame, effects: effects, target: (tw,th), command: command)
                renderPass.colorAttachments[0].loadAction = .clear
                guard let enc = command.makeRenderCommandEncoder(descriptor: renderPass) else { throw VideoError("无法呈现画面") }
                enc.setRenderPipelineState(renderer.screen)
                enc.setViewport(MTLViewport(originX: floor((sw-dw)/2),originY: floor((sh-dh)/2),width: dw,height: dh,znear: 0,zfar: 1))
                enc.setFragmentTexture(output.picture, index: 0)
                enc.setFragmentTexture(output.original, index: 1)
                var params = SIMD4<Float>(effects.compare && !effects.bypass ? 0.5 : 0,
                                          Float(1/dw), Float(orientation.0), orientation.1 ? 1 : 0)
                enc.setFragmentBytes(&params, length: MemoryLayout.size(ofValue: params), index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                let metrics = flow.metrics
                if let next {
                    let inserted = next.generated
                    let stamp = next.trace
                    let sent = CACurrentMediaTime()
                    drawable.addPresentedHandler { drawable in
                        let shown = drawable.presentedTime
                        metrics.presented(shown, generated: inserted)
                        if let stamp {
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
                command.present(drawable)
                command.commit()
                submitted = true
                let note = renderer.usingSpatial ? "MetalFX · \(tw)×\(th)" :
                    (renderer.spatialFailed ? "MetalFX 不可用，已使用普通缩放" : "Metal · \(tw)×\(th)")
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
