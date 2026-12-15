import Foundation
import VeyraBridge

// Veyra measures time in 100 ns ticks. Avoid converting invalid media timestamps.
private func ticks(_ seconds: Double) -> Int64 {
    Int64(clamping: Int((min(1e11, max(-1e11, seconds)) * 10_000_000).rounded()))
}

public final class Cadence {
    private let handle = vr_cadence_new()
    public init() {}
    deinit { vr_cadence_delete(handle) }
    public func accept(_ seconds: Double, fps: Double, halfRate: Bool) -> Bool {
        seconds.isFinite && vr_accept(handle, ticks(seconds), fps, halfRate)
    }
    public static func canInterpolate(_ a: Double, _ b: Double, fps: Double) -> Bool {
        guard fps.isFinite, fps > 0 else { return false }
        return (0.45...1.65).contains((b - a) * fps)
    }
}

/// Must be called under the owner's statistics lock, including resets.
public final class EventRate {
    private let handle = vr_rate_new()
    public init() {}
    deinit { vr_rate_delete(handle) }
    public func reset(at time: Double) { vr_reset(handle, ticks(time)) }
    public func mark(at time: Double) { vr_complete(handle, ticks(time)) }
    public func value(at time: Double) -> Double { vr_value(handle, ticks(time)) }
}

/// A stream switch invalidates work already submitted on the processing queue.
public final class PreviewQueue<Element> {
    private let mutex = NSLock()
    private var items: [Element] = []
    private var epoch: UInt64 = 0
    private var discarded = 0
    private let limit: Int
    public init(capacity: Int) { precondition(capacity > 0); limit = capacity }
    public var generation: UInt64 { mutex.withLock { epoch } }
    public var dropped: Int { mutex.withLock { discarded } }
    @discardableResult public func reset() -> UInt64 {
        mutex.withLock {
            epoch &+= 1
            discarded = 0
            items.removeAll(keepingCapacity: true)
            return epoch
        }
    }
    @discardableResult public func push(_ item: Element, generation: UInt64) -> Bool {
        mutex.withLock {
            guard generation == epoch else { return false }
            if items.count == limit {
                items.removeFirst()
                discarded += 1
            }
            items.append(item)
            return true
        }
    }
    public func pop(livePair: Bool = false, liveSingle: Bool = false) -> Element? {
        mutex.withLock {
            if liveSingle && items.count >= 2 {
                let stale = items.count - 1
                items.removeFirst(stale)
                discarded += stale
            } else if livePair && items.count >= 4 {
                // Leave one slot for jitter. If a whole pair has accumulated,
                // catch up without separating the newest midpoint and original.
                let stale = (items.count - 2) / 2 * 2
                items.removeFirst(stale)
                discarded += stale
            }
            return items.isEmpty ? nil : items.removeFirst()
        }
    }
}

public enum DisplayTiming {
    public static func lowDelay(live: Bool, rate: Double, doubling: Bool, hz: Double) -> Bool {
        let sixty = (59...61).contains(hz)
        let oneTwenty = (118...122).contains(hz)
        return live && doubling && (29.5...30.5).contains(rate) && (sixty || oneTwenty)
    }

    /// Wake the Metal view immediately for live paired interpolation and single-frame passthrough.
    public static func directLive(live: Bool, rate: Double, doubling: Bool, hz: Double) -> Bool {
        if lowDelay(live: live, rate: rate, doubling: doubling, hz: hz) { return true }
        let sixty = (59...61).contains(hz)
        let oneTwenty = (118...122).contains(hz)
        return live && !doubling && rate.isFinite && rate >= 15 && rate <= hz + 1.0 && (sixty || oneTwenty)
    }

    /// Pace a 30->60 live pair across two refreshes on a 120 Hz panel.
    public static func minimumPresentationDuration(live: Bool, rate: Double,
                                                   doubling: Bool, hz: Double) -> Double? {
        guard lowDelay(live: live, rate: rate, doubling: doubling, hz: hz),
              (118...122).contains(hz), rate.isFinite, rate > 0 else { return nil }
        // Keep slack below one 120 Hz period so WindowServer does not round
        // this to a full period and produce a 25 ms catch-up interval.
        return max(0, 1.0 / (rate * 2.0) - 0.002)
    }

    /// Mirrored displays share one view. Avoid generating intermediates that the
    /// slower physical output cannot show, without changing the system mode.
    public static func refresh(system: Double, mirrors: [Double]) -> Double {
        ([system] + mirrors).filter { $0.isFinite && $0 >= 20 }.min() ?? 60
    }
    public static func drawRate(hz: Double, source: Double, doubling: Bool) -> Int {
        let rate = source * (doubling ? 2 : 1)
        // Run at a clean display divisor for evenly spaced output on fast panels.
        // Keep the display link at native rate for fractional pulldown.
        if rate >= 47 && hz > rate + 1 {
            let divisor = (hz / rate).rounded()
            if divisor >= 2 && abs(hz / divisor - rate) < 0.5 { return Int((hz/divisor).rounded()) }
        }
        return Int(hz.rounded())
    }
}
