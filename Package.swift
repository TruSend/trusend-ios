// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "TruSendSDK",
    // macOS is listed only so that `swift test` runs on a developer machine without a simulator.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "TruSendSDK", targets: ["TruSendSDK"])],
    targets: [
        .target(name: "TruSendSDK", resources: [.copy("PrivacyInfo.xcprivacy"), .copy("Strings"), .copy("Brand")]),
    ],
    swiftLanguageModes: [.v6]
)
