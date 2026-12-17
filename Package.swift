// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "IcomRemote",
    platforms: [
        .iOS("27.2"),
        .macOS(.v15)
    ],
    products: [
        .library(name: "IcomProtocol", targets: ["IcomProtocol"]),
        .library(name: "IcomAudio", targets: ["IcomAudio"])
    ],
    targets: [
        .target(
            name: "IcomProtocol",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "IcomAudio",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "IcomProtocolTests",
            dependencies: ["IcomProtocol"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "IcomAudioTests",
            dependencies: ["IcomAudio"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
