import Foundation
import Metal
import CoreMedia
import CoreVideo

/// Synthetic video for a device-free trial. Never touches a camera or microphone.
final class DemoScene {
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let shader: MTLComputePipelineState
    private let pool: PixelPool
    init() throws {
        var cache: CVMetalTextureCache?
        guard let device = MTLCreateSystemDefaultDevice(), let q = device.makeCommandQueue(),
              let url = Bundle.main.url(forResource: "Valley", withExtension: "metal") ?? Bundle.module.url(forResource: "Valley", withExtension: "metal"),
              CVMetalTextureCacheCreate(nil,nil,device,nil,&cache) == kCVReturnSuccess, let cache
        else { throw VideoError("演示资源不可用") }
        let lib = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        guard let fn = lib.makeFunction(name: "valley") else { throw VideoError("演示着色器缺失") }
        shader = try device.makeComputePipelineState(function: fn)
        self.queue = q
        self.cache = cache
        pool = try PixelPool(width: 1920, height: 1080)
    }
    func image(_ index: Int64) throws -> VideoFrame {
        let pixel = try pool.make()
        guard let cmd = queue.makeCommandBuffer(), let encoder = cmd.makeComputeCommandEncoder()
        else { throw VideoError("无法生成演示画面") }
        var references: [CVMetalTexture] = []
        encoder.setComputePipelineState(shader)
        for n in 0...1 {
            var ref: CVMetalTexture?
            let attrs = [kCVMetalTextureUsage: MTLTextureUsage.shaderWrite.rawValue] as CFDictionary
            let rc = CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixel,attrs,n == 0 ? .r8Unorm : .rg8Unorm,1920 >> n,1080 >> n,n,&ref)
            guard rc == 0, let ref, let t = CVMetalTextureGetTexture(ref) else {
                encoder.endEncoding()
                throw VideoError("无法创建演示纹理")
            }
            references.append(ref)
            encoder.setTexture(t, index: n)
        }
        var seconds = Float(index) / 30
        encoder.setBytes(&seconds, length: 4, index: 0)
        encoder.dispatchThreads(.init(width: 960, height: 540, depth: 1), threadsPerThreadgroup: .init(width: 16,height: 8,depth: 1))
        encoder.endEncoding()
        cmd.commit()
        withExtendedLifetime(references) { cmd.waitUntilCompleted() }
        CVMetalTextureCacheFlush(cache, 0)
        if let error = cmd.error { throw error }
        return VideoFrame(pixel, time: CMTime(value: index, timescale: 30))
    }
}
