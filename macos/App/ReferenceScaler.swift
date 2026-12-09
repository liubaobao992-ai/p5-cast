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

    func scale(_ input: CVPixelBuffer, to output: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(input) == videoNV12,
              CVPixelBufferGetPixelFormatType(output) == videoNV12,
              let command = queue.makeCommandBuffer() else { return false }
        var surfaces: [CVMetalTexture] = []
        for i in 0..<2 {
            guard let src = plane(input, i, output: false), let dst = plane(output, i, output: true),
                  let a = CVMetalTextureGetTexture(src), let b = CVMetalTextureGetTexture(dst) else { return false }
            surfaces += [src,dst]
            filters[i].encode(commandBuffer: command, sourceTexture: a, destinationTexture: b)
        }
        command.commit()
        command.waitUntilCompleted()
        withExtendedLifetime(surfaces) {}
        guard command.status == .completed else { return false }
        CVBufferPropagateAttachments(input, output)
        return true
    }
}
