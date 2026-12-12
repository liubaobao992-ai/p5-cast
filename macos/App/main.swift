import AppKit

let arguments = CommandLine.arguments
if arguments.contains("--self-test") {
    do {
        try checkInterpolation()
        try checkExtrapolation()
        try checkGPU()
        try checkFlow()
        try checkFirstCopies()
        try checkDemo()
        if arguments.contains("--media-test") {
            try checkMedia()
            try checkSession()
        }
        if let i = arguments.firstIndex(of: "--card-test") {
            guard arguments.count > i+1 else { throw VideoError("--card-test 需要指定采集卡名称") }
            try checkCard(arguments[i+1])
        }
        if arguments.contains("--benchmark") { try checkUHD() }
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
