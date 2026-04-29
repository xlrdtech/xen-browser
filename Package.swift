// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "XenBrowser",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "XenBrowser",
            path: "Sources/XenBrowser",
            linkerSettings: [
                .linkedFramework("WebKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("Network")
            ]
        )
    ]
)
