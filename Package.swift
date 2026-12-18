// swift-tools-version: 6.0

import PackageDescription
import Foundation

#if os(Windows)
// Bootstrap the native terminal without the Apple renderer or POSIX host.
// Native SSH is pending: upstream NIOSSH has no supported Windows CSPRNG.
let package = Package(
    name: "Graftty",
    products: [
        .library(name: "GrafttyWindowsTerminal", targets: ["GrafttyWindowsTerminal"]),
    ],
    targets: [
        .target(name: "CGrafttyConPTY", linkerSettings: [.linkedLibrary("kernel32")]),
        .target(name: "GrafttyWindowsTerminal", dependencies: ["CGrafttyConPTY"]),
        .testTarget(name: "GrafttyWindowsTerminalTests", dependencies: ["GrafttyWindowsTerminal"]),
    ],
    swiftLanguageModes: [.v5]
)
#else
let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
#if os(Linux)
// xtool evaluates the manifest on the build host even when targeting iOS.
let isDarwinCrossBuild = ProcessInfo.processInfo.environment["GRAFTTY_DARWIN_CROSS_BUILD"] == "1"
let isLinux = !isDarwinCrossBuild
#else
let isDarwinCrossBuild = false
let isLinux = false
#endif

let tailcatDependencies: [Target.Dependency] = ["GrafttyTailcat"]
let tailcatTargets: [Target] = {
    if !isLinux {
        return [
            .binaryTarget(name: "CTailcat", path: ".deps/Tailcat.xcframework"),
            .target(name: "GrafttyTailcat", dependencies: ["CTailcat", "GrafttyProtocol"],
                    path: "Sources/GrafttyTailcat", linkerSettings: [
                        .linkedFramework("Security"), .linkedFramework("CoreFoundation"), .linkedLibrary("resolv")
                    ])
        ]
    }
    // The runner links Tailcat's C archive, built from the same pin as the
    // Apple xcframework by `scripts/deps prepare tailcat`.
    let tailcatLibrary = repositoryRoot.appendingPathComponent(".deps/tailcat-linux")
    guard FileManager.default.fileExists(atPath: tailcatLibrary.appendingPathComponent("libtailcat.a").path) else {
        fatalError("Tailcat is not prepared. Run scripts/deps prepare tailcat.")
    }
    return [
        .systemLibrary(name: "CTailcat", path: "Sources/CTailcatLinux"),
        .target(name: "GrafttyTailcat", dependencies: ["CTailcat", "GrafttyProtocol"],
                path: "Sources/GrafttyTailcat", linkerSettings: [
                    .unsafeFlags(["-L" + tailcatLibrary.path]),
                ]),
    ]
}()

// libghostty is built from the pinned Ghostty commit and the patch series in
// deps/ghostty by `scripts/deps prepare`, which links it into .deps/ and
// records its input key (see deps/README.md). scripts/swiftpm and bundle.sh
// prepare it automatically; Xcode users run `scripts/deps prepare --platforms
// macos,ios` once. The key plus the header's content hash also form a compiler
// definition that changes Clang's module context hash, so a changed header
// never meets a stale libghostty.pcm while repackaging identical headers keeps
// incremental CI builds warm.
let rendererSettings: [SwiftSetting] = {
    guard !isLinux else { return [] }
    let deps = repositoryRoot.appendingPathComponent(".deps")
    guard let line = try? String(contentsOf: deps.appendingPathComponent("ghostty.key"), encoding: .utf8),
          let key = line.split(separator: " ").first, key.count == 64 else {
        fatalError("libghostty is not prepared. Run scripts/deps prepare (add --platforms macos,ios for Xcode).")
    }
    let slice = isDarwinCrossBuild ? "ios-arm64" : "macos-arm64_x86_64"
    let header = deps.appendingPathComponent("GhosttyKit.xcframework/\(slice)/Headers/libghostty/ghostty.h")
    let headerDigest: String = {
        guard let bytes = try? Data(contentsOf: header) else { return "0" }
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in bytes {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 &*= 0x100000001b3
            h2 ^= UInt64(byte)
        }
        let hex1 = String(h1, radix: 16)
        let hex2 = String(h2, radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex1.count)) + hex1
            + String(repeating: "0", count: max(0, 16 - hex2.count)) + hex2
    }()
    let rendererIdentity = key.prefix(32) + "_" + headerDigest
    return [
        .unsafeFlags(["-Xcc", "-DGRAFTTY_RENDERER_" + rendererIdentity]),
        .define("GRAFTTY_PAGED_HISTORY"),
    ]
}()
// GhosttyKit and GhosttyTerminal came from Lakr233/libghostty-spm (MIT; see
// deps/ghostty/LICENSE-libghostty-spm). They keep its Swift 6 settings.
let ghosttySwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("ExistentialAny"),
] + rendererSettings

// CI runs `swift build` / `swift test` which default to the debug
// configuration; matching that here means warnings fail the local
// build too and we don't find out from a CI round-trip. Release
// configuration stays lenient so a future Swift version's new
// warnings don't block shipping.
let strictWarnings: [SwiftSetting] = [
    .unsafeFlags(["-warnings-as-errors"], .when(configuration: .debug)),
] + rendererSettings

let containerProcessDependencies: [Target.Dependency] = isLinux ? [.product(name: "Subprocess", package: "swift-subprocess")] : []
let appleDependencies: [Package.Dependency] = isLinux ? [] : [
    .package(url: "https://github.com/swiftlang/swift-cmark.git", from: "0.9.0"),
    .package(url: "https://github.com/Lakr233/DisplayLink.git", from: "3.0.1"),
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
]
let appleKitDependencies: [Target.Dependency] = isLinux ? [] : [.product(name: "Sparkle", package: "Sparkle")]
let cliRemoteClientDependencies: [Target.Dependency] = isLinux ? [] : ["GrafttyRemoteClient"]
let linuxExecutableLinkerSettings: [LinkerSetting] = isLinux
    ? [.unsafeFlags(["-Xlinker", "--disable-new-dtags", "-Xlinker", "-rpath", "-Xlinker", "$ORIGIN/../lib"])]
    : []
let cryptoDependencies: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
let linuxKitExclusions = ["Updater", "Editor", "Model/PNGThumbnail.swift",
                          "Ports/PortBindingsModel.swift"]
// GrafttyKitTests compiles every file on Linux except `Apple/` (tests that
// need AppKit, macOS-only APIs or GrafttyKit code excluded from Linux) and
// this list of files not yet ported, each annotated with what blocks it (an
// open issue, or a tool or API the Linux build lacks; #687 tracks the rest).
// Shrink it as files are ported or moved under `Apple/`; do not add to it.
// scripts/check-linux-test-allowlist.py checks both.
let linuxPendingKitTests = [
    "Git/WorktreeMonitorTests.swift", // contentStreamCountForTesting is macOS-only (FSEvents)
    "Remote/ZmxAttachEngineTests.swift", // runs the bundled macOS zmx
    "SidebarHostNavigationTests.swift", // uses ProjectIconDiscovery (ImageIO)
    "Teams/ShellStartupCommandTests.swift", // needs zsh
    "Web/AgentCompletionsEndpointTests.swift", // HTTPS via the trust-all URLSession client (Security serverTrust)
    "Web/GhosttyKeybindingsEndpointTests.swift", // HTTPS via the trust-all URLSession client (Security serverTrust)
    "Web/WebServerAuthTests.swift", // HTTPS via the trust-all URLSession client (Security serverTrust)
    "Web/WebServerDeleteEndpointTests.swift", // HTTPS via the trust-all URLSession client (Security serverTrust)
    "Web/WebServerIntegrationTests.swift", // HTTPS via the trust-all URLSession client (Security serverTrust)
    "Web/WebServerWorktreeEndpointTests.swift", // HTTPS via the trust-all URLSession client (Security serverTrust)
    "WorktreeSleep/ShellSleepActivityTests.swift", // needs zsh
    "Zmx/ZmxLauncherTests.swift", // #653: Linux zmx path case
    "Zmx/ZmxNativeHostManagedIntegrationTests.swift", // runs the bundled macOS zmx
    "Zmx/ZmxResizePropagationTests.swift", // runs the bundled macOS zmx
    "Zmx/ZmxSurvivalIntegrationTests.swift", // runs the bundled macOS zmx
]
let appleTargets: Set<String> = ["GhosttyKit", "GhosttyTerminal", "GhosttyTerminalTests", "libghostty", "AppcastUpdater", "appcast-updater", "AppcastUpdaterTests", "Graftty", "GrafttyCommandUI", "GrafttyCommandUITests", "GrafttyMobileKit",
                               "GrafttyMobileKitTests", "GrafttyTests", "OwnershipModelTests", "GrafttyRemoteClientTests",
                               "GrafttyRemoteTestSupport", "GrafttyPush", "GrafttyPushReceiver", "GrafttyPushTests"]

let package = Package(
    name: "Graftty",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v17), .watchOS(.v10)],
    products: ([
        .executable(name: "Graftty", targets: ["Graftty"]),
        // Product name "graftty-cli" (not "graftty") to avoid case-insensitive
        // filesystem collision with the "Graftty" app binary. When the app is
        // bundled for distribution, this binary is installed as "graftty"
        // at Graftty.app/Contents/Helpers/graftty (`scripts/bundle.sh`) — not
        // `Contents/MacOS/`, since the GUI binary `Graftty` lives there and a
        // sibling lowercase `graftty` would resolve to the GUI on case-
        // insensitive volumes. See `BundlePathSanitizer` for the runtime
        // PATH override that protects spawned panes from the same trap.
        .executable(name: "graftty-cli", targets: ["GrafttyCLI"]),
        .executable(name: "graftty-runner", targets: ["GrafttyRunner"]),
        .executable(name: "appcast-updater", targets: ["appcast-updater"]),
        .library(name: "GrafttyKit", targets: ["GrafttyKit"]),
        .library(name: "GrafttyHostAgent", targets: ["GrafttyHostAgent"]),
        .library(name: "GrafttyWindowsTerminal", targets: ["GrafttyWindowsTerminal"]),
        .library(name: "GrafttyRemoteClient", targets: ["GrafttyRemoteClient"]),
        .library(name: "GrafttyCommandUI", targets: ["GrafttyCommandUI"]),
        .library(name: "GrafttyPushReceiver", targets: ["GrafttyPushReceiver"]),
        .library(name: "GrafttyMobileKit", targets: ["GrafttyMobileKit"]),
        .library(name: "GrafttyWatchKit", targets: ["GrafttyWatchKit"]),
        // Test-only: the iOS test bundles (Apps/GrafttyMobile/project.yml)
        // can link a package product, not a bare target.
        .library(name: "GrafttyRemoteTestSupport", targets: ["GrafttyRemoteTestSupport"]),
    ] as [Product]).filter { !isLinux || !["appcast-updater", "Graftty", "GrafttyCommandUI", "GrafttyMobileKit", "GrafttyRemoteTestSupport", "GrafttyPushReceiver"].contains($0.name) },
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        // REMOTE-9.26: SSHChannelWindow mirrors this release line's 64-packet window.
        .package(path: ".deps/swift-nio-ssh"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.26.0"),
        .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.22.0"),
        .package(url: "https://github.com/stencilproject/Stencil.git", from: "0.15.1"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.2"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", revision: "b9778b054bbdbf2e81deef0494ffecb8683c1e4a"),
    ] + appleDependencies,
    targets: ([
        .target(name: "GrafttyWatchKit", swiftSettings: strictWarnings),
        .testTarget(name: "GrafttyWatchKitTests", dependencies: ["GrafttyWatchKit"], swiftSettings: strictWarnings),
        .target(name: "CGrafttyConPTY"),
        .target(
            name: "GrafttyWindowsTerminal",
            dependencies: [.target(name: "CGrafttyConPTY", condition: .when(platforms: [.windows]))],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyWindowsTerminalTests",
            dependencies: ["GrafttyWindowsTerminal"],
            swiftSettings: strictWarnings
        ),
        .testTarget(name: "GrafttyWindowsTransportTests", dependencies: [
            "GrafttyTunnel",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "Crypto", package: "swift-crypto"),
        ], swiftSettings: strictWarnings),
        .target(
            name: "CGrafttyZlib",
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "GrafttyProtocol",
            dependencies: ["CGrafttyZlib"] + cryptoDependencies,
            exclude: isLinux ? ["UI"] : [],
            swiftSettings: strictWarnings
        ),
        .target(
            name: "GrafttyCommandUI",
            dependencies: [
                "GrafttyWatchKit",
                "GrafttyProtocol",
                "GhosttyTerminal",
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            ],
            resources: [.process("Resources")],
            swiftSettings: strictWarnings
        ),
        .target(
            name: "AppcastUpdater",
            swiftSettings: strictWarnings
        ),
        .target(
            name: "GrafttyKit",
            dependencies: [
                "GrafttyProtocol",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Stencil", package: "Stencil"),
            ] + appleKitDependencies + cryptoDependencies + containerProcessDependencies,
            exclude: isLinux ? linuxKitExclusions : [],
            resources: [
                .copy("Web/Resources"),
                .copy("AgentPlugins"),
                .copy("HostSetup/Resources/linux-install.sh"),
                .copy("Teams/Resources/codex-wrapper.sh"),
                // Vendored ghostty runtime resources (CONFIG-2.5) — see
                // GhosttyResources/ghostty/PROVENANCE.md. `ghostty` and
                // `terminfo` land at the bundle root as siblings, mirroring
                // Ghostty.app's Contents/Resources layout, which is what
                // ZmxSpawnConfiguration.availableGhosttyTerminfoDir probes.
                .copy("GhosttyResources/ghostty"),
                .copy("GhosttyResources/terminfo"),
            ],
            swiftSettings: strictWarnings
        ),
        .target(
            name: "GrafttyTunnel",
            dependencies: [
                "GrafttyProtocol",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ],
            swiftSettings: strictWarnings
        ),
        .target(
            name: "GrafttyHostAgent",
            dependencies: [
                "GrafttyTunnel",
                "GrafttyKit",
                "GrafttyProtocol",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
            ] + cryptoDependencies,
            swiftSettings: strictWarnings
        ),
        .target(
            name: "GrafttyRemoteClient",
            dependencies: [
                "GrafttyTunnel",
                "GrafttyProtocol",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ] + cryptoDependencies + tailcatDependencies,
            swiftSettings: strictWarnings
        ),
        .target(name: "GrafttyPushReceiver", dependencies: ["GrafttyProtocol"], swiftSettings: strictWarnings),
        .target(name: "GrafttyPush", dependencies: ["GrafttyProtocol", "GrafttyRemoteClient"], swiftSettings: strictWarnings),
        .testTarget(name: "GrafttyPushTests", dependencies: ["GrafttyPush"], swiftSettings: strictWarnings),
        .executableTarget(
            name: "Graftty",
            dependencies: [
                "GrafttyWatchKit",
                "GrafttyKit",
                "GrafttyHostAgent",
                "GrafttyRemoteClient",
                "GrafttyProtocol",
                "GrafttyPush",
                "GrafttyCommandUI",
                "GhosttyKit",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "Stencil", package: "Stencil"),
            ] + tailcatDependencies,
            swiftSettings: strictWarnings
        ),
        .executableTarget(
            name: "GrafttyRunner",
            dependencies: ["GrafttyKit", "GrafttyProtocol", "GrafttyHostAgent",
                           .product(name: "ArgumentParser", package: "swift-argument-parser")] + cryptoDependencies + tailcatDependencies,
            swiftSettings: strictWarnings,
            linkerSettings: linuxExecutableLinkerSettings
        ),
        .executableTarget(
            name: "GrafttyCLI",
            dependencies: [
                "GrafttyKit",
                "GrafttyProtocol",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ] + cliRemoteClientDependencies,
            swiftSettings: strictWarnings,
            linkerSettings: linuxExecutableLinkerSettings
        ),
        .executableTarget(
            name: "appcast-updater",
            dependencies: ["AppcastUpdater"],
            swiftSettings: strictWarnings
        ),
        // Shared test scaffolding (#477), with AppKit fixtures limited to macOS.
        .target(
            name: "GrafttyTestSupport",
            path: "Tests/GrafttyTestSupport",
            swiftSettings: strictWarnings
        ),
        // The loopback SSH server shared by the GrafttyRemoteClient,
        // GrafttyMobileKit, and Graftty test targets (#477).
        .target(
            name: "GrafttyRemoteTestSupport",
            dependencies: [
                "GrafttyRemoteClient",
                "GrafttyTunnel",
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ] + cryptoDependencies,
            path: "Tests/GrafttyRemoteTestSupport",
            swiftSettings: strictWarnings
        ),
        .target(
            name: "GrafttyKitTestSupport",
            dependencies: ["GrafttyKit"],
            path: "Tests/GrafttyKitTestSupport",
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyTunnelTests",
            dependencies: ["GrafttyTunnel", .product(name: "NIOCore", package: "swift-nio"),
                           .product(name: "NIOPosix", package: "swift-nio"),
                           .product(name: "NIOEmbedded", package: "swift-nio"),
                           .product(name: "NIOSSH", package: "swift-nio-ssh")],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyRunnerTests",
            dependencies: ["GrafttyRunner", "GrafttyRemoteClient", "GrafttyKit", "GrafttyProtocol"] + cryptoDependencies + tailcatDependencies,
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyProtocolTests",
            dependencies: ["GrafttyProtocol", "GrafttyTestSupport"] + cryptoDependencies,
            exclude: isLinux ? ["UI", "WorktreePanesTests.swift"] : [],
            resources: [.copy("Fixtures")],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyCommandUITests",
            dependencies: ["GrafttyCommandUI", "GrafttyTestSupport"],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "AppcastUpdaterTests",
            dependencies: ["AppcastUpdater"],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyKitTests",
            dependencies: ["GrafttyKit", "GrafttyProtocol", "GrafttyTestSupport", "GrafttyKitTestSupport",
                           .product(name: "NIOEmbedded", package: "swift-nio")] + cryptoDependencies,
            exclude: isLinux ? ["Apple"] + linuxPendingKitTests : [],
            resources: [
                // Agent Chat tests read these through #filePath.
                .copy("AgentChat/ChatFixtures"),
                .process("Hosting/Fixtures"),
                .copy("Web/Fixtures"),
            ],
            swiftSettings: strictWarnings
        ),
        .binaryTarget(name: "libghostty", path: ".deps/GhosttyKit.xcframework"),
        .target(
            name: "GhosttyKit",
            dependencies: ["libghostty"],
            swiftSettings: ghosttySwiftSettings,
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Carbon", .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "GhosttyTerminal",
            dependencies: ["GhosttyKit", .product(name: "DisplayLink", package: "DisplayLink")],
            // xtool on Linux cannot compile string catalogs.
            exclude: isDarwinCrossBuild ? ["Resources/Localizable.xcstrings"] : [],
            resources: [
                .copy("Resources/Ghostty"),
                .copy("Resources/terminfo"),
            ] + (isDarwinCrossBuild ? [] : [.process("Resources/Localizable.xcstrings")]),
            swiftSettings: ghosttySwiftSettings
        ),
        .testTarget(
            name: "GhosttyTerminalTests",
            dependencies: ["GhosttyKit", "GhosttyTerminal"],
            swiftSettings: ghosttySwiftSettings
        ),
        .target(
            name: "GrafttyMobileKit",
            dependencies: [
                "GrafttyWatchKit",
                "GrafttyRemoteClient",
                "GrafttyProtocol",
                "GrafttyPush",
                "GrafttyPushReceiver",
                "GrafttyCommandUI",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                "GhosttyTerminal",
            ],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyMobileKitTests",
            dependencies: ["GrafttyMobileKit", "GrafttyRemoteTestSupport"],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyRemoteClientTests",
            dependencies: [
                "GrafttyRemoteClient",
                "GrafttyRemoteTestSupport",
                "GrafttyTunnel",
                "GrafttyProtocol",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ] + cryptoDependencies,
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "GrafttyTests",
            dependencies: ["Graftty", "GrafttyWatchKit", "GrafttyCLI", "GrafttyTestSupport", "GrafttyKitTestSupport", "GrafttyRemoteTestSupport"],
            swiftSettings: strictWarnings
        ),
        .testTarget(
            name: "OwnershipModelTests",
            dependencies: ["Graftty", "GrafttyKit", "GrafttyMobileKit", "GrafttyProtocol"],
            path: "Tests/OwnershipModelTests",
            exclude: ["README.md"],
            swiftSettings: strictWarnings
        ),
    ] as [Target]).filter { !isLinux || !appleTargets.contains($0.name) } + tailcatTargets + (isLinux ? [
        .testTarget(
            name: "GrafttyDirectSSHTests",
            dependencies: ["GrafttyHostAgent", "GrafttyRemoteClient", "GrafttyKit", "GrafttyProtocol"] + cryptoDependencies,
            path: "Tests/GrafttyTests/Remote/SSH",
            sources: ["DirectSSHLoopbackTests.swift", "AWSLiveHostTests.swift", "AWSLiveMCPTests.swift", "AWSLiveMCPContainerTests.swift"],
            swiftSettings: strictWarnings
        ),
    ] : []),
    swiftLanguageModes: [.v5]
)
#endif
