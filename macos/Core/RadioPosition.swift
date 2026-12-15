import Foundation

/// Fraction of the available travel, excluding the caption box itself.
/// A bottom or right edge stays pinned when the text wraps or the window changes.
public struct RadioPosition: Equatable {
    public let x: CGFloat
    public let y: CGFloat

    public init(saved: [Double]? = nil) {
        guard let saved, saved.count == 2, saved.allSatisfy({ (0...1).contains($0) }) else {
            x = 1
            y = 0.18
            return
        }
        x = saved[0]
        y = saved[1]
    }

    public var saved: [Double] { [x, y] }

    public func moved(by delta: CGSize, in area: CGSize, box: CGSize) -> Self {
        func translate(_ fraction: CGFloat, _ amount: CGFloat, _ travel: CGFloat) -> Double {
            guard travel > 0, amount.isFinite else { return fraction }
            return min(1, max(0, fraction + amount / travel))
        }
        return Self(saved: [translate(x, delta.width, area.width - box.width),
                            translate(y, delta.height, area.height - box.height)])
    }

    public func origin(in area: CGSize, box: CGSize) -> CGPoint {
        CGPoint(x: x * max(0, area.width - box.width), y: y * max(0, area.height - box.height))
    }
}
