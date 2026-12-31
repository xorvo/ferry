// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FerryBar",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FerryBar", targets: ["FerryBar"]),
    ],
    targets: [
        .executableTarget(
            name: "FerryBar",
            path: "Sources/FerryBar"
        ),
    ]
)
