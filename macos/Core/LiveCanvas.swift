import Foundation

public enum CaptureFullscreenMode: String {
    case uhd, qhd, native

    public var lowLatency: Bool { self != .native }

    public static func preferred(stored: String?, legacyQHD: Bool?) -> Self {
        if let stored, let mode = Self(rawValue: stored) { return mode }
        // Default to 4K (3840x2160) MetalFX low-latency fullscreen for best image quality.
        if let legacyQHD { return legacyQHD ? .qhd : .native }
        return .uhd
    }
}

public enum LiveCanvas {
    /// Fullscreen capture follows the hosting screen, including its Retina scale.
    public static func fullscreenSize(points: CGSize, backingScale: CGFloat,
                                      mode: CaptureFullscreenMode) -> CGSize? {
        guard backingScale.isFinite, backingScale > 0 else { return nil }
        let width = (points.width * backingScale).rounded()
        let height = (points.height * backingScale).rounded()
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return limit(width: width, height: height, live: true, fullscreen: true, mode: mode)
            ?? CGSize(width: width, height: height)
    }

    /// Return a pixel size only when the live fullscreen drawable needs a cap.
    public static func limit(width: Double, height: Double, live: Bool,
                             fullscreen: Bool, mode: CaptureFullscreenMode) -> CGSize? {
        guard live, fullscreen, mode.lowLatency, width.isFinite, height.isFinite,
              width > 0, height > 0 else { return nil }
        let maximum = mode == .uhd ? CGSize(width: 3840, height: 2160) : CGSize(width: 2560, height: 1440)
        let ratio = min(maximum.width / width, maximum.height / height)
        guard ratio < 1 else { return nil }
        return CGSize(width: max(1, (width * ratio).rounded()),
                      height: max(1, (height * ratio).rounded()))
    }

    public static func limit(width: Double, height: Double, live: Bool,
                             fullscreen: Bool, qhd: Bool) -> CGSize? {
        limit(width: width, height: height, live: live, fullscreen: fullscreen, mode: qhd ? .qhd : .native)
    }
}
