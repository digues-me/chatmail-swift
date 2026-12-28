// swift-tools-version: 6.2
import Foundation
import PackageDescription

// scripts/build-core.sh puts a local core in Vendor/; consumers download the released one.
let localCore = FileManager.default.fileExists(
    atPath: Context.packageDirectory + "/Vendor/CDeltaChat.xcframework")
let core: Target = localCore
    ? .binaryTarget(name: "CDeltaChat", path: "Vendor/CDeltaChat.xcframework")
    : .binaryTarget(
        name: "CDeltaChat",
        url: "https://github.com/digues-me/chatmail-swift/releases/download/v0.1.5/CDeltaChat.xcframework.zip",
        checksum: "9d84f2465a401199ae2ab6ff01bd8b2d4383af9152483034285c5b7be0847982")

let package = Package(
    name: "chatmail-swift",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "Chatmail", targets: ["Chatmail"])],
    targets: [
        core,
        .target(name: "Chatmail", dependencies: ["CDeltaChat"], linkerSettings: [
            .linkedFramework("Security"),
            .linkedFramework("SystemConfiguration"),
            .linkedFramework("CoreFoundation"),
            .linkedLibrary("iconv"),
        ]),
        .testTarget(name: "ChatmailTests", dependencies: ["Chatmail"]),
    ]
)
