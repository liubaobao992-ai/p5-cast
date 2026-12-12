import Foundation
import CoreVideo
import Metal
import VeyraCore

/// Runs on VideoFlow's serial worker. The next transport sample consumes one
/// four-byte motion count. Never stall capture or wait for a GPU fence.
final class CapturePhaseProbe {
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private let counter: MTLBuffer
    private var preceding: VideoFrame?
    private var pending: (command: MTLCommandBuffer, index: Int)?
    private var index = 0
    private var phase = FirstCopyPhase()

    init?() {
        var ref: CVMetalTextureCache?
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, gpu, nil, &ref) == kCVReturnSuccess, let ref,
              let file = Bundle.main.url(forResource: "Enhance", withExtension: "metal")
                    ?? Bundle.module.url(forResource: "Enhance", withExtension: "metal"),
              let source = try? String(contentsOf: file, encoding: .utf8),
              let lib = try? gpu.makeLibrary(source: source, options: nil),
              let fn = lib.makeFunction(name: "captureChanges"),
              let pipeline = try? gpu.makeComputePipelineState(function: fn),
              pipeline.maxTotalThreadsPerThreadgroup >= 256,
              let counter = gpu.makeBuffer(length: 4, options: .storageModeShared) else { return nil }
        self.queue = queue
        self.cache = ref
        self.pipeline = pipeline
        self.counter = counter
    }

    private func luma(_ p: CVPixelBuffer) -> CVMetalTexture? {
        var cv: CVMetalTexture?
        guard CVPixelBufferGetPixelFormatType(p) == videoNV12,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, p, nil, .r8Unorm,
                  CVPixelBufferGetWidthOfPlane(p, 0), CVPixelBufferGetHeightOfPlane(p, 0),
                  0, &cv) == kCVReturnSuccess else { return nil }
        return cv
    }

    func reset() {
        preceding = nil
        pending = nil
        index = 0
        phase = FirstCopyPhase()
        CVMetalTextureCacheFlush(cache, 0)
    }

    func prefersCurrent(_ current: VideoFrame, fps: Double) -> Bool {
        defer { preceding = current; index += 1 }
        if index.isMultiple(of: 60) { CVMetalTextureCacheFlush(cache, 0) }
        let adjacent = preceding.map { last in
            current.width == last.width && current.height == last.height &&
                (0.75...1.25).contains((current.time.seconds - last.time.seconds) * fps)
        } ?? false
        if let item = pending {
            let cmd = item.command
            guard cmd.status == .completed || cmd.status == .error else {
                phase = FirstCopyPhase()
                return false
            }
            if cmd.status == .completed && adjacent && item.index == index-1 {
                let count = counter.contents().load(as: UInt32.self)
                phase.record(index: item.index, changed: Int(count))
            } else { phase = FirstCopyPhase() }
            pending = nil
        }
        guard adjacent, let preceding, let a = luma(preceding.buffer), let b = luma(current.buffer),
              let first = CVMetalTextureGetTexture(a), let last = CVMetalTextureGetTexture(b),
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else {
            phase = FirstCopyPhase()
            return false
        }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(first, index: 0)
        enc.setTexture(last, index: 1)
        enc.setBuffer(counter, offset: 0, index: 0)
        enc.dispatchThreadgroups(.init(width: 1,height: 1,depth: 1),
                                 threadsPerThreadgroup: .init(width: 256,height: 1,depth: 1))
        enc.endEncoding()
        cmd.addCompletedHandler { _ in withExtendedLifetime((preceding.buffer, current.buffer, a, b)) {} }
        pending = (cmd, index)
        cmd.commit()
        return phase.prefers(index)
    }
}
