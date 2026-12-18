// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FotosDeCarpetas",
    platforms: [.macOS(.v14)],
    products: [.library(name: "PhotoCore", targets: ["PhotoCore"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "PhotoCore", dependencies: ["CSQLite"]),
        .testTarget(name: "PhotoCoreTests", dependencies: ["PhotoCore"])
    ]
)
