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
                      url: "https://github.com/warrenm/GLTFKit2/releases/download/0.5.17/GLTFKit2.xcframework.zip",
                      checksum:"75488bf3782defe708efde258c644c0753d321d4fa6398a9c1f67a913b13a560")
    ]
)
