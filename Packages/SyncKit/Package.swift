// swift-tools-version: 6.0
import PackageDescription

// 「同步到 Mac」的共用部分：手机 App 和 Mac 命令行都依赖它。只用系统框架，没有第三方依赖。
let package = Package(
    name: "SyncKit",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "SyncKit", targets: ["SyncKit"])
    ],
    targets: [
        .target(name: "SyncKit"),
        .testTarget(name: "SyncKitTests", dependencies: ["SyncKit"])
    ]
)
