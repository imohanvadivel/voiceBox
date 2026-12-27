// swift-tools-version:5.10
import PackageDescription
import Foundation

// Embed Resources/Info.plist into the executable's __TEXT,__info_plist section so that a bare
// `swift build` / `swift run` binary has a bundle identifier and NSMicrophoneUsageDescription
// (required by TCC for microphone access). The release .app bundle also ships the same plist.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let infoPlistPath = packageRoot.appendingPathComponent("Resources/Info.plist").path

// Toolchain workaround: newer macOS SDKs (27+) declare SwiftUI's `@State` / `@Entry` as macros
// implemented by `SwiftUIMacros`, a compiler plugin that ships only with Xcode, not with the
// Command Line Tools. If Xcode's plugin is present, point the compiler at it. Without Xcode, build
// against the macOS 26 SDK instead (property-wrapper based `@State`):
//   SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk swift build
let xcodeMacroPlugins = "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
var swiftFlags: [String] = []
if ProcessInfo.processInfo.environment["VOICEBOX_NO_SDK_WORKAROUND"] == nil,
   FileManager.default.fileExists(atPath: xcodeMacroPlugins + "/libSwiftUIMacros.dylib") {
    swiftFlags = ["-plugin-path", xcodeMacroPlugins]
}

// Release builds favor a small binary: size-optimized code and dead-code stripping.
// (build_app.sh also strips local symbols from the bundled executables.)
let releaseSwiftFlags: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]
let releaseLinkerFlags: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]

let package = Package(
    name: "VoiceBox",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "VoiceBox", targets: ["VoiceBox"]),
        .executable(name: "VoiceBoxService", targets: ["VoiceBoxService"])
    ],
    targets: [
        .executableTarget(name: "VoiceBoxService", path: "Sources/VoiceBoxService",
                          swiftSettings: releaseSwiftFlags, linkerSettings: releaseLinkerFlags),
        .executableTarget(
            name: "VoiceBox",
            path: "Sources/VoiceBox",
            swiftSettings: [.unsafeFlags(swiftFlags)] + releaseSwiftFlags,
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", infoPlistPath,
                ])
            ] + releaseLinkerFlags
        )
    ],
    swiftLanguageVersions: [.v5]
)
