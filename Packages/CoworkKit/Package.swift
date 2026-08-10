// swift-tools-version: 5.9
import PackageDescription

// CoworkKit holds every piece of logic that is not a SwiftUI view: the Anthropic
// client, the agent loop, the tools, the workspace sandbox and persistence.
//
// It deliberately declares a macOS platform as well as iOS. Nothing in here may
// import UIKit — that keeps `swift test --package-path Packages/CoworkKit`
// runnable straight from the terminal on a Mac, with no simulator involved.
// UIKit-dependent work (document picker, background tasks, notifications) lives
// in the app target instead.
let package = Package(
    name: "CoworkKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CoworkKit", targets: ["CoworkKit"]),
    ],
    targets: [
        .target(name: "CoworkKit"),
        .testTarget(name: "CoworkKitTests", dependencies: ["CoworkKit"]),
    ]
)
