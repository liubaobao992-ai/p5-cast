import CoreVideo
import Metal
import MetalPerformanceShaders

/// Used only by the interpolation worker. Each NV12 plane has its own filter;
/// no RGB round trip or readback before VideoToolbox consumes the IOSurface.
final class ReferenceScaler {
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let filters: [MPSImageLanczosScale]

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), MPSSupportsMTLDevice(device),
              let queue = device.makeCommandQueue() else { return nil }
        var storage: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &storage) == kCVReturnSuccess,
              let storage else { return nil }
        self.queue = queue
        self.cache = storage
        filters = [MPSImageLanczosScale(device: device), MPSImageLanczosScale(device: device)]
    }

    private func plane(_ image: CVPixelBuffer, _ i: Int, output: Bool) -> CVMetalTexture? {
        let usage: MTLTextureUsage = output ? [.shaderWrite, .shaderRead] : .shaderRead
        let attrs = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        var cv: CVMetalTexture?
        let code = CVMetalTextureCacheCreateTextureFromImage(nil, cache, image, attrs,
                    i == 0 ? .r8Unorm : .rg8Unorm, CVPixelBufferGetWidthOfPlane(image, i),
                    CVPixelBufferGetHeightOfPlane(image, i), i, &cv)
        return code == kCVReturnSuccess ? cv : nil
    }

    // Keep the camera IOSurface and both plane views alive until the last
    // Metal consumer finishes, even if the worker's timeout expires.
    struct Submission {
        let input: CVPixelBuffer
        let command: MTLCommandBuffer
        let surfaces: [CVMetalTexture]
    }
    func encode(_ input: CVPixelBuffer, to output: CVPixelBuffer) -> Submission? {
        guard CVPixelBufferGetPixelFormatType(input) == videoNV12,
              CVPixelBufferGetPixelFormatType(output) == videoNV12,
              let command = queue.makeCommandBuffer() else { return nil }
        var surfaces: [CVMetalTexture] = []
        for i in 0..<2 {
            guard let src = plane(input, i, output: false), let dst = plane(output, i, output: true),
                  let a = CVMetalTextureGetTexture(src), let b = CVMetalTextureGetTexture(dst) else { return nil }
            surfaces += [src,dst]
            filters[i].encode(commandBuffer: command, sourceTexture: a, destinationTexture: b)
        }
        CVBufferPropagateAttachments(input, output)
        CVMetalTextureCacheFlush(cache, 0)
        return Submission(input: input, command: command, surfaces: surfaces)
    }
    func scale(_ input: CVPixelBuffer, to output: CVPixelBuffer) -> Bool {
        guard let step = encode(input, to: output) else { return false }
        step.command.commit()
        step.command.waitUntilCompleted()
        withExtendedLifetime(step) {}
        return step.command.status == .completed
    }
}
