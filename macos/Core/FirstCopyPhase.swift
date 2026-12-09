/// Infer which transport slot first carries the game's new picture. A confident
/// decision requires several changes each followed by an unchanged sample.
/// Weak differences, still frames, gaps and continuous 60 Hz motion give no vote.
public struct FirstCopyPhase {
    private var last = -1, latestVote = -1, parity = -1, votes = 0
    private var changedLast = false

    public init() {}
    public mutating func record(index: Int, changed: Int) {
        if index - latestVote > 12 { votes = 0 }
        if index != last + 1 {
            votes = 0
            changedLast = false
        }
        if changed >= 8 {
            if parity != index % 2 { votes = 0 }
            parity = index % 2
        } else if changed == 0 && changedLast {
            votes = min(votes + 1, 3)
            latestVote = index
        }
        changedLast = changed >= 8
        last = index
    }
    public func prefers(_ index: Int) -> Bool {
        index == last + 1 && votes >= 3 && index % 2 == parity && index - latestVote <= 12
    }
}
