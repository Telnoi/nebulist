// swift-tools-version:5.9
// Nebulist for Windows (and Linux): the processing engine of the Mac app as a command-line tool.
//
// The engine files are the Mac app's own sources, copied in by sync.sh / sync.ps1 before a build (they are
// not kept here twice). The Shims folder stands in for the few Apple frameworks those files import.
// This package is not used by the Mac build (build.sh compiles Sources/ directly).
import PackageDescription

let shims = ["NebulistPortable", "SwiftUI", "AppKit", "Accelerate", "CoreGraphics", "ImageIO", "UniformTypeIdentifiers", "Compression"]

let package = Package(
    name: "NebulistWindows",
    targets: shims.map { name in
        .target(name: name, dependencies: name == "ImageIO" ? ["CoreGraphics", "Compression"] : [], path: "Shims/\(name)")
    } + [
        .executableTarget(
            name: "nebulist",
            dependencies: shims.map { .target(name: $0) },
            path: "Core",
            exclude: ["README.md"],
            linkerSettings: [
                // sockets, the Open / Browse for Folder dialogs, COM, and the console
                .linkedLibrary("ws2_32", .when(platforms: [.windows])),
                .linkedLibrary("comdlg32", .when(platforms: [.windows])),
                .linkedLibrary("shell32", .when(platforms: [.windows])),
                .linkedLibrary("ole32", .when(platforms: [.windows])),
                .linkedLibrary("user32", .when(platforms: [.windows])),
                .linkedLibrary("kernel32", .when(platforms: [.windows])),
            ]
        ),
    ]
)
