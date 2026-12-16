// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "BoltTransfer",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "BoltTransfer", targets: ["BoltTransfer"])],
    targets: [
        .executableTarget(name: "BoltTransfer"),
        .testTarget(name: "BoltTransferTests", dependencies: ["BoltTransfer"])
    ]
)
