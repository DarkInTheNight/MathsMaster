// swift-tools-version: 6.0

// MathsMaster: a Swift Playgrounds app project (MathsMaster2: fresh project name + app ID; the old MathsMaster identity is retired).
// Owned by the repo: change it here (in git), not through Playgrounds' settings UI,
// so Playgrounds never rewrites it and drops keys.

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "MathsMaster2",
    platforms: [
        .iOS("26.0")
    ],
    products: [
        .iOSApplication(
            name: "MathsMaster2",
            targets: ["AppModule"],
            bundleIdentifier: "com.darkinthenight.mathsmaster2",
            displayVersion: "0.1",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .leaf),
            accentColor: .presetColor(.teal),
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad]))
            ]
            // No `capabilities:` here on purpose. v0.15 (no capabilities) built in Swift Playground 4.7; v0.16-v0.18
            // added `.microphone(purposeString:)` and stopped building on the iPad while CI stayed green (CI parses
            // the manifest with Xcode's AppleProductTypes, Playgrounds with its own). To get the voice mic, add
            // Microphone in Playgrounds' App Settings > Capabilities (the app degrades gracefully without it).
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "."
        )
    ],
    swiftLanguageModes: [.v5]
)
