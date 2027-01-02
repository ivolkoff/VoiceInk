// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TinyASRRuntime",
    platforms: [.macOS(.v14)],
    products: [.library(name: "TinyASRRuntime", type: .dynamic, targets: ["TinyASRRuntime"])],
    dependencies: [
        .package(url: "https://github.com/cayde-6/TinyASRSwift.git", revision: "706a0c8591e524e80a542babc6b07658ccfcd8cb")
    ],
    targets: [
        .target(name: "TinyASRRuntime", dependencies: [.product(name: "TinyASR", package: "TinyASRSwift")])
    ]
)
