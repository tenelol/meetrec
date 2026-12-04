// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Embed an Info.plist into the executable so macOS can show usage descriptions
// when meetrec itself is the process responsible for a privacy prompt.
let infoPlist = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/meetrec/Info.plist").path

let package = Package(
    name: "meetrec",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "meetrec", targets: ["meetrec"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0")
    ],
    targets: [
        .target(
            name: "MeetrecKit",
            dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .executableTarget(
            name: "meetrec",
            dependencies: ["MeetrecKit"],
            exclude: ["Info.plist"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", infoPlist])
            ]
        ),
        // Development tool for the verification scripts; not a product, so it is not installed.
        .executableTarget(name: "meetrec-pack", dependencies: ["MeetrecKit"]),
        .testTarget(name: "MeetrecKitTests", dependencies: ["MeetrecKit"]),
    ]
)
