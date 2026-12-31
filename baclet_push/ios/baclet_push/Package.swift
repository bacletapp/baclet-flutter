// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "baclet_push",
    platforms: [.iOS("12.0")],
    products: [.library(name: "baclet-push", targets: ["baclet_push"])],
    dependencies: [],
    targets: [.target(name: "baclet_push", dependencies: [])]
)
