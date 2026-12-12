public struct FrameStamp {
    public let pts: Double
    public let arrival: Double
    public var latest: Double
    public var began = 0.0
    public var ready = 0.0
    public init(pts: Double, arrival: Double) {
        self.pts = pts
        self.latest = pts
        self.arrival = arrival
    }
    public func midpoint(after first: FrameStamp) -> FrameStamp {
        var stamp = FrameStamp(pts: (first.pts + pts) / 2, arrival: arrival)
        stamp.latest = pts
        return stamp
    }
    public func extrapolated(after first: FrameStamp) -> FrameStamp {
        var stamp = FrameStamp(pts: pts + (pts - first.pts) / 2, arrival: arrival)
        stamp.latest = pts
        return stamp
    }
    public func finish(began: Double, ready: Double, draw: Double, sent: Double, shown: Double) -> [Double]? {
        guard shown > 0, shown.isFinite, arrival.isFinite, arrival > 0, arrival <= began,
              began <= ready, ready <= draw, draw <= sent, sent <= shown else { return nil }
        // Retain signed PTS offsets for clock validation, never clamp them.
        return [shown-pts, shown-arrival, arrival-latest, latest-pts, began-arrival,
                ready-began, draw-ready, sent-draw, shown-sent].map { $0 * 1000 }
    }
}
