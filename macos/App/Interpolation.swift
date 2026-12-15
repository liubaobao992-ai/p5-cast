import Foundation
import VeyraCore
import CoreMedia
import CoreVideo
import VideoToolbox
import Metal

struct VideoError: LocalizedError {
    let detail: String
    init(_ message: String) { detail = message }
    var errorDescription: String? { detail }
}

let videoNV12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

// Keep just these values in presentation callbacks, never the pixel buffer.
struct GenerationInfo: Equatable {
    enum Method: String { case interpolation = "插帧推理", extrapolation = "外推" }
    let method: Method
    let width: Int
    let height: Int
    var label: String { "\(method.rawValue) \(width)×\(height)" }
}

struct VideoFrame {
    let buffer: CVPixelBuffer
    let time: CMTime
    let generation: GenerationInfo?
    var generated: Bool { generation != nil }
    var trace: FrameStamp?
    var liveCapture = false
    // Live 2K midpoints borrow both full-size luma planes for stationary detail.
    var detailReferences: (CVPixelBuffer, CVPixelBuffer)?
    // The intermediate can retain its native NV12 surface until the Metal decode.
    var presentationSize: (width: Int, height: Int)?
    var displayWidth: Int { presentationSize?.width ?? width }
    var displayHeight: Int { presentationSize?.height ?? height }
    init(_ buffer: CVPixelBuffer, time: CMTime, method: GenerationInfo.Method? = nil) {
        self.buffer = buffer
        self.time = time
        generation = method.map {
            GenerationInfo(method: $0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        }
    }
    var width: Int { CVPixelBufferGetWidth(buffer) }
    var height: Int { CVPixelBufferGetHeight(buffer) }
}

final class PixelPool {
    private let pool: CVPixelBufferPool
    init(width: Int, height: Int, attributes: [String: Any] = [:]) throws {
        var spec = attributes
        spec[kCVPixelBufferWidthKey as String] = width
        spec[kCVPixelBufferHeightKey as String] = height
        spec[kCVPixelBufferPixelFormatTypeKey as String] = videoNV12
        spec[kCVPixelBufferMetalCompatibilityKey as String] = true
        spec[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
        var result: CVPixelBufferPool?
        let code = CVPixelBufferPoolCreate(nil, nil, spec as CFDictionary, &result)
        guard code == kCVReturnSuccess, let result else { throw VideoError("无法建立视频缓冲池（\(code)）") }
        pool = result
    }
    func make() throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 12] as CFDictionary
        let code = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &result)
        guard code == kCVReturnSuccess, let result else { throw VideoError("视频缓冲区忙（\(code)）") }
        return result
    }
}

/// Owned by the serial video worker. Live QHD can share a Metal submission with the scaler.
private final class NativePair {
    private let processor = VTFrameProcessor()
    private let pool: PixelPool
    private let width: Int, height: Int

    init(width: Int, height: Int) throws {
        self.width = width
        self.height = height
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let config = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1)
        else { throw VideoError("此设备不支持 \(width)×\(height) 低延迟插帧") }
        pool = try PixelPool(width: width, height: height, attributes: config.destinationPixelBufferAttributes)
        try processor.startSession(configuration: config)
    }
    deinit { processor.endSession() }

    private final class Completion: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        var error: Error?
    }

    func midpoint(_ a: VideoFrame, _ b: VideoFrame,
                  scale: ReferenceScaler.Submission? = nil) throws -> VideoFrame {
        guard a.width == width, b.width == width, a.height == height, b.height == height,
              CVPixelBufferGetPixelFormatType(a.buffer) == videoNV12,
              CVPixelBufferGetPixelFormatType(b.buffer) == videoNV12,
              b.time > a.time else { throw VideoError("参考帧格式或时间不连续") }
        let t = CMTimeAdd(a.time, CMTimeMultiplyByRatio(CMTimeSubtract(b.time, a.time), multiplier: 1, divisor: 2))
        let output = try pool.make()
        CVBufferPropagateAttachments(b.buffer, output)
        guard let before = VTFrameProcessorFrame(buffer: a.buffer, presentationTimeStamp: a.time),
              let current = VTFrameProcessorFrame(buffer: b.buffer, presentationTimeStamp: b.time),
              let target = VTFrameProcessorFrame(buffer: output, presentationTimeStamp: t),
              let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: current, previousFrame: before,
                interpolationPhase: [0.5], destinationFrames: [target])
        else { throw VideoError("VideoToolbox 无法使用当前帧") }
        let completion = Completion()
        if let scale {
            // The scaler has already encoded both planes. VT consumes them in
            // the same command buffer, without an intervening CPU wait.
            let command = scale.command
            processor.process(with: command, parameters: params)
            let inputs = (scale.input, scale.surfaces, params)
            command.addCompletedHandler { finished in
                if finished.status != .completed {
                    completion.error = finished.error ?? VideoError("Metal 插帧失败")
                }
                withExtendedLifetime(inputs) {}
                completion.ready.signal()
            }
            command.commit()
        } else {
            processor.process(parameters: params) { _, error in
                completion.error = error
                withExtendedLifetime(params) {}
                completion.ready.signal()
            }
        }
        guard completion.ready.wait(timeout: .now() + 2) == .success else { throw VideoError("插帧超时") }
        if let error = completion.error { throw error }
        return VideoFrame(output, time: t, method: .interpolation)
    }
}

// The configuration initializer accepts some sizes the processor cannot run.
// Only the synthesized image passes through a reduced-size inference surface.
// The camera and decoder originals reach Metal at their full resolution.
final class Interpolation {
    private let native: NativePair
    private let small: PixelPool?
    private var transfer: VTPixelTransferSession?
    private lazy var referenceScaler = ReferenceScaler()
    private(set) var usedGPUResize = false
    private(set) var usedJointSubmission = false
    private var cached: (source: VideoFrame, reduced: VideoFrame)?
    let modelWidth: Int, modelHeight: Int

    init(width: Int, height: Int, fastLive: Bool = false) throws {
        typealias VT = VTLowLatencyFrameInterpolationConfiguration
        var dimension = 1920, pixels = 1920 * 1080
        if #available(macOS 27, *) {
            dimension = VT.maximumDimension(forSpatialScaleFactor: 1) ?? dimension
            pixels = VT.maximumPixelCount(forSpatialScaleFactor: 1) ?? pixels
        }
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { throw VideoError("无效的画面尺寸") }
        if fastLive && width == 2560 && height == 1440 {
            dimension = min(dimension,1280)
            pixels = min(pixels,1280 * 720)
        }
        let ratio = min(1, Double(dimension) / Double(max(width, height)), sqrt(Double(pixels)/Double(width*height)))
        modelWidth = Int(Double(width) * ratio / 2) * 2
        modelHeight = Int(Double(height) * ratio / 2) * 2
        guard modelWidth > 0, modelHeight > 0 else { throw VideoError("当前设备没有可用的插帧尺寸") }
        native = try NativePair(width: modelWidth, height: modelHeight)
        if modelWidth != width || modelHeight != height {
            small = try PixelPool(width: modelWidth, height: modelHeight)
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr
            else { throw VideoError("无法创建系统缩放器") }
        } else {
            small = nil
        }
    }
    deinit { if let transfer { VTPixelTransferSessionInvalidate(transfer) } }
    private func resize(_ frame: VideoFrame, _ target: PixelPool) throws -> VideoFrame {
        guard let transfer else { throw VideoError("缩放器不可用") }
        let output = try target.make()
        usedGPUResize = referenceScaler?.scale(frame.buffer, to: output) == true
        if usedGPUResize { return VideoFrame(output, time: frame.time, method: frame.generation?.method) }
        let status = VTPixelTransferSessionTransferImage(transfer, from: frame.buffer, to: output)
        guard status == noErr else { throw VideoError("视频缩放失败（\(status)）") }
        return VideoFrame(output, time: frame.time, method: frame.generation?.method)
    }
    func midpoint(_ a: VideoFrame, _ b: VideoFrame) throws -> VideoFrame {
        guard let small else { return try native.midpoint(a, b) }
        let first: VideoFrame
        if let cached, cached.source.buffer === a.buffer && cached.source.time == a.time {
            first = cached.reduced
        } else { first = try resize(a, small) }
        let last: VideoFrame
        var scale: ReferenceScaler.Submission?
        // Only use the combined path for tested 1440p live capture
        // configuration. Files and other formats use the standard VT API.
        if #available(macOS 27, *), a.liveCapture, b.liveCapture,
           b.width == 2560, b.height == 1440,
           (modelWidth == 1920 && modelHeight == 1080) || (modelWidth == 1280 && modelHeight == 720),
           let scaler = referenceScaler, let target = try? small.make(),
           let encoded = scaler.encode(b.buffer, to: target) {
            last = VideoFrame(target, time: b.time)
            scale = encoded
            usedGPUResize = true
        } else {
            last = try resize(b, small)
        }
        var intermediate = try native.midpoint(first, last, scale: scale)
        usedJointSubmission = scale != nil
        cached = (b, last)
        if a.liveCapture && b.liveCapture && b.width == 2560 && b.height == 1440 &&
            modelWidth == 1280 && modelHeight == 720 {
            intermediate.detailReferences = (a.buffer,b.buffer)
        }
        intermediate.presentationSize = (b.width,b.height)
        return intermediate
    }
}
