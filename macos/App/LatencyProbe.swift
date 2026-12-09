import VeyraCore
import QuartzCore
import Foundation

struct Observation {
    let trace: FrameStamp
    let inserted: Bool
    let draw: Double
    let sent: Double
    let shown: Double
    var values: [Double]? {
        trace.finish(began: trace.began, ready: trace.ready, draw: draw, sent: sent, shown: shown)
    }
    var line: String {
        let prefix = [trace.pts, trace.latest, trace.arrival, trace.began, trace.ready, draw, sent, shown]
        let ms = values ?? Array(repeating: Double.nan,count: 9)
        return (prefix + [inserted ? 1:0, values == nil ? 0:1] + ms).enumerated().map { i, x in
            (i == 8 || i == 9) ? String(Int(x)) : String(x)
        }.joined(separator: ",")
    }
}
final class LatencyProbe {
    // Only explicit card checks trace timestamps. Never retain camera images.
    static let enabled = CommandLine.arguments.contains("--latency") &&
        (CommandLine.arguments.contains("--live-test") ||
         (CommandLine.arguments.contains("--self-test") && CommandLine.arguments.contains("--card-test")))
    static let shared = LatencyProbe()
    private let lock = NSLock()
    private var observations = [Observation]()
    func add(_ row: Observation) {
        lock.withLock { observations.append(row) }
    }
    func report(start: Double, end: Double) -> Bool {
        let rows = lock.withLock { observations.filter { $0.draw >= start && $0.draw < end } }
        let header = "pts_s,latest_s,arrival_s,began_s,ready_s,draw_s,sent_s,show_s,mid,valid,total,app,capture,lookahead,dispatch,process,queue,encode,present"
        print(header)
        for row in rows { print(row.line) }
        let valid = rows.compactMap { $0.values }.map { $0[0] }.filter { $0.isFinite }.sorted()
        guard valid.count >= Int((end-start)*50) else { return false }
        let mid = (valid[(valid.count-1)/2] + valid[valid.count/2])/2
        let p95 = valid[Int(ceil(0.95*Double(valid.count)))-1]
        print(String(format:"Latency · %d/%d frames · median %.2f ms · P95 %.2f ms",valid.count,rows.count,mid,p95))
        return true
    }
}
