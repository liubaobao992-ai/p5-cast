// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VeyraMac",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "VeyraBridge", path: "Bridge"),
        .target(name: "VeyraCore", dependencies: ["VeyraBridge"], path: "Core"),
        .testTarget(name: "TimingTests", dependencies: ["VeyraCore"], path: "Tests")
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx20
)
