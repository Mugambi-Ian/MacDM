// swift-tools-version: 6.2
import PackageDescription

// Dependency order (SPEC.md section 4.2 rule 3), no cycles:
// Models < Store < Engine < Post, Feeds, Import, Capture < Media < Queue
// (Media uses only the hardened XML reader of Feeds, Import only the file formats of Torrent,
// which itself comes after Store.)
let base: [Target.Dependency] = ["MacDMModels"]
let throughStore = base + ["MacDMStore"]
let throughEngine = throughStore + ["MacDMEngine"]
let middle: [Target.Dependency] = ["MacDMMedia", "MacDMPost", "MacDMFeeds", "MacDMImport", "MacDMCapture"]
let everything = throughEngine + middle + ["MacDMQueue"]

let modules: [(name: String, dependencies: [Target.Dependency])] = [
    ("MacDMModels", []),
    ("MacDMStore", base),
    ("MacDMEngine", throughStore),
    ("MacDMMedia", throughEngine + ["MacDMFeeds"]),
    ("MacDMPost", throughEngine),
    ("MacDMFeeds", throughEngine),
    ("MacDMImport", throughEngine + ["MacDMTorrent"]),
    ("MacDMCapture", throughEngine),
    ("MacDMTorrent", throughStore),
    ("MacDMSearch", throughStore + ["MacDMFeeds"]),
    ("MacDMQueue", throughEngine + middle),
]

let settings: [SwiftSetting] = [.swiftLanguageMode(.v6), .treatAllWarnings(as: .error)]

let package = Package(
    name: "MacDMCore",
    platforms: [.macOS(.v26)],
    products: modules.map { .library(name: $0.name, targets: [$0.name]) }
        // For the app's unit tests, which run the real queue against the range server.
        + [.library(name: "MacDMTestSupport", targets: ["MacDMTestSupport"])]
        + [.executable(name: "macdm-cli", targets: ["macdm-cli"])],
    targets: modules.map { .target(name: $0.name, dependencies: $0.dependencies, swiftSettings: settings) }
        + [
            .executableTarget(name: "macdm-cli", dependencies: everything + ["MacDMTorrent"], swiftSettings: settings),
            // Shared by test targets only; nothing that ships may depend on it.
            .target(name: "MacDMTestSupport", dependencies: base, swiftSettings: settings),
        ]
        + modules.map {
            .testTarget(
                name: "\($0.name)Tests",
                // Web seeds are tested with the real HTTP engine, which only the queue joins to the torrent client.
                dependencies: $0.dependencies + ($0.name == "MacDMTorrent" ? ["MacDMEngine", "MacDMQueue"] : []) + [.init(stringLiteral: $0.name), "MacDMTestSupport"],
                swiftSettings: settings)
        }
)
