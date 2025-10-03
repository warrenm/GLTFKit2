//swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "GLTFKit2",
    platforms: [
        .macOS("14.0"), .macCatalyst("17.0"), .iOS("17.0"), .tvOS("17.0"), .visionOS("1.3")
    ],
    products: [
        .library(name: "GLTFKit2",
                 targets: [ "GLTFKit2" ])
    ],
    targets: [
        .binaryTarget(name: "GLTFKit2",
                      url: "https://github.com/warrenm/GLTFKit2/releases/download/0.5.16/GLTFKit2.xcframework.zip",
                      checksum:"96c4a11732f84ba6a5d5da1da70508dd0102af7918d76aeb6154fef6cfc05667")
    ]
)
