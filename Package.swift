// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AgentBar",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AgentBarCore", targets: ["AgentBarCore"]),
        .library(name: "AgentBarCollectors", targets: ["AgentBarCollectors"]),
        .executable(name: "agentbar", targets: ["agentbar"]),
        .executable(name: "AgentBarApp", targets: ["AgentBarApp"]),
    ],
    targets: [
        // The collector contract: the record, untrusted-value readers, the
        // scan and limits caches, HTTP, Keychain, accounts, routing, and the
        // shared readers of other harnesses' stores (Claude Code, Codex, pi/omp,
        // opencode). No AppKit.
        .target(name: "AgentBarCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        // One collector per agent, each printing one UsageRecord.
        .target(name: "AgentBarCollectors", dependencies: ["AgentBarCore"]),
        // CLI: `agentbar collect`, `agentbar account …`, `agentbar default …`, `agentbar launch …`.
        .executableTarget(name: "agentbar", dependencies: ["AgentBarCore", "AgentBarCollectors"], path: "Sources/AgentBarCLI"),
        // The menu bar app: status item + panel.
        .executableTarget(name: "AgentBarApp", dependencies: ["AgentBarCore", "AgentBarCollectors"],
                          resources: [.copy("Assets")]),
        .testTarget(name: "AgentBarCoreTests", dependencies: ["AgentBarCore"]),
        .testTarget(name: "AgentBarCollectorsTests", dependencies: ["AgentBarCore", "AgentBarCollectors"]),
        // The app's pure logic (limits, formatting, lines, sync, keys, drag).
        .testTarget(name: "AgentBarAppTests", dependencies: ["AgentBarApp", "AgentBarCore"]),
    ]
)
