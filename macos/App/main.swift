import Foundation
do {
    try checkInterpolation()
    try checkGPU()
    try checkFlow()
    if CommandLine.arguments.contains("--benchmark") { try checkUHD() }
} catch {
    fputs("FAILED: \(error as NSError)\n", stderr)
    exit(1)
}
