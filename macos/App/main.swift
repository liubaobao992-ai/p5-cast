import AppKit

if CommandLine.arguments.contains("--self-test") {
do {
    try checkInterpolation()
    try checkGPU()
    try checkFlow()
    try checkDemo()
    if CommandLine.arguments.contains("--media-test") { try checkMedia(); try checkSession() }
    if let i = CommandLine.arguments.firstIndex(of: "--card-test"), CommandLine.arguments.count > i+1 { try checkCard(CommandLine.arguments[i+1]) }
    if CommandLine.arguments.contains("--benchmark") { try checkUHD() }
} catch {
    fputs("FAILED: \(error as NSError)\n", stderr)
    exit(1)
}
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    app.run()
    withExtendedLifetime(delegate) {}
}
