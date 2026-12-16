// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "SkydiveCore", platforms: [.macOS(.v26)],
  products: [.library(name: "SkydiveCore", targets: ["SkydiveCore"])],
  targets: [
    .target(name: "SkydiveCore"),
    .testTarget(name: "CoreTests", dependencies: ["SkydiveCore"], path: "Tests"),
  ])
