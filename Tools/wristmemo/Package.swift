// swift-tools-version: 6.0
import PackageDescription

// Mac 端命令行 wristmemo：后台接收手机推来的记录、配对、查询。只依赖 SyncKit 和系统框架。
let package = Package(
    name: "wristmemo",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "../../Packages/SyncKit")
    ],
    targets: [
        .target(
            name: "WristMemoMac",
            dependencies: [.product(name: "SyncKit", package: "SyncKit")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "wristmemo", dependencies: ["WristMemoMac"]),
        .testTarget(name: "WristMemoMacTests", dependencies: ["WristMemoMac", .product(name: "SyncKit", package: "SyncKit")])
    ]
)
