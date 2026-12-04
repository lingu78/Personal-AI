// swift-tools-version: 6.2
// Personal AI (internally LocalAgent): a native macOS app that runs a local LLM as a chat
// assistant and agent.
//
// The app itself is App/PersonalAI.xcodeproj: a thin app target on top of `LocalAgentUI` and the
// other libraries here. Build it with Xcode 26+ or `scripts/build-app.sh`. This package also holds
// the tests and `localagent-eval`. Plain `swift build` cannot compile MLX's Metal shaders.
// `swift test` works for the core and store test targets.

import PackageDescription

/// Targets that only compile on macOS (MLX, AppKit/SwiftUI, Network.framework).
let macOnly: TargetDependencyCondition? = .when(platforms: [.macOS])

let package = Package(
    name: "LocalAgent",
    platforms: [
        // Liquid Glass and the new icon format need macOS 26.
        .macOS(.v26)
    ],
    products: [
        // The app's UI and everything under it; App/PersonalAI.xcodeproj links this.
        .library(name: "LocalAgentUI", targets: ["LocalAgentUI"]),
        .executable(name: "localagent-eval", targets: ["LocalAgentEval"]),
        .library(name: "LocalAgentCore", targets: ["LocalAgentCore"]),
    ],
    dependencies: [
        // Inference. Default traits are disabled: the FoundationModels bridge needs the
        // macOS 27 SDK and is not used.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0", traits: []),
        // MLX itself (memory statistics and cache control); same range mlx-swift-lm 3.33.0 requires.
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")),
        // Tokenizers and Jinja chat templates for mlx-swift-lm.
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"),
        // Persistence.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
        // HTML parsing for fetch_url and the DuckDuckGo provider.
        .package(url: "https://github.com/scinfu/SwiftSoup", exact: "2.14.5"),
        // Model Context Protocol client.
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "0.12.1"),
        // Markdown rendering in the chat UI.
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", exact: "2.4.1"),
    ],
    targets: [
        // Platform-independent core: agent loop, tools, permissions, catalog, server logic.
        // Must keep building on Linux (no AppKit, SwiftUI, Network.framework or MLX).
        .target(
            name: "LocalAgentCore",
            dependencies: [
                .product(name: "SwiftSoup", package: "SwiftSoup")
            ],
            resources: [
                .process("Resources/model-catalog.json")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // SQLite persistence (GRDB).
        .target(
            name: "LocalAgentStore",
            dependencies: [
                "LocalAgentCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // MLX inference engine (macOS only).
        .target(
            name: "LocalAgentMLX",
            dependencies: [
                "LocalAgentCore",
                .product(name: "MLX", package: "mlx-swift", condition: macOnly),
                .product(name: "MLXLLM", package: "mlx-swift-lm", condition: macOnly),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm", condition: macOnly),
                .product(name: "Tokenizers", package: "swift-transformers", condition: macOnly),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // MCP client adapter: exposes MCP server tools as AgentTools.
        .target(
            name: "LocalAgentMCP",
            dependencies: [
                "LocalAgentCore",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Read-only Mail, Calendar, Contacts, Reminders and Notes for the agent (macOS only:
        // EventKit, Contacts and Apple Events through /usr/bin/osascript).
        .target(
            name: "LocalAgentPersonalData",
            dependencies: ["LocalAgentCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The SwiftUI app (scenes, views, app model). The app bundle, Info.plist, entitlements,
        // icon and translations live in App/PersonalAI.xcodeproj.
        .target(
            name: "LocalAgentUI",
            dependencies: [
                "LocalAgentCore",
                "LocalAgentStore",
                "LocalAgentMLX",
                "LocalAgentMCP",
                "LocalAgentPersonalData",
                .product(name: "MarkdownUI", package: "swift-markdown-ui"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Evaluation harness: runs the agent headless against 10 scripted tasks.
        .executableTarget(
            name: "LocalAgentEval",
            dependencies: [
                "LocalAgentCore",
                "LocalAgentMLX",
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LocalAgentCoreTests",
            dependencies: ["LocalAgentCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "LocalAgentStoreTests",
            dependencies: ["LocalAgentStore", "LocalAgentCore", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
