// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "CodexPresence", platforms: [.macOS(.v13)],
  targets: [
    .executableTarget(name: "CodexPresence", path: "Sources"),
    .testTarget(name: "PresenceTests", dependencies: ["CodexPresence"], path: "Tests"),
  ])
