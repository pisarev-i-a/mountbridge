// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Swift Package Manager manifest for MountBridge core libraries.
// Enables IDE navigation, Xcode integration, and modular compilation on macOS 14+.
//
// Note: Full app bundle packaging, static C NTFS tools, and standalone @main
// test harnesses are built hermetically with Apple Command Line Tools via:
//   python3 Scripts/build-ntfs-tools.py
//   python3 Scripts/build.py

import PackageDescription

let package = Package(
    name: "MountBridge",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "MountBridgeCore",
            targets: ["MountBridgeCore"]
        ),
        .library(
            name: "MountBridgeNativeNTFS",
            targets: ["MountBridgeNativeNTFS"]
        ),
    ],
    targets: [
        .target(
            name: "MountBridgeCore",
            path: "Sources",
            exclude: [
                "App.swift",
                "BlockerRelease.swift",
                "FSKitNTFS",
                "FormatUI.swift",
                "HelpUI.swift",
                "Helper.swift",
                "Installer",
                "MaintenanceUI.swift",
                "LocalNFS",
                "NTFSCache",
                "NTFSPreflight.c",
                "NTFSReplay",
                "NTFSUndo.c",
                "NativeNTFS",
                "OnboardingUI.swift",
                "SettingsUI.swift",
            ],
            sources: [
                "Localization.swift",
                "Core.swift",
                "Ejection.swift",
                "NTFS.swift",
                "NTFSBackend.swift",
                "NTFSHandoff.swift",
                "NTFSMount.swift",
                "Recovery.swift",
                "Maintenance.swift",
                "Rescue.swift",
                "Format.swift",
            ],
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .target(
            name: "MountBridgeNativeNTFS",
            path: "Sources/NativeNTFS",
            exclude: [
                "Bridge.swift",
                "CLI.swift",
                "Extension.swift",
                "NativeFS.h",
                "NativeFS.m",
            ],
            sources: [
                "Reader.swift",
                "Image.swift",
            ]
        ),
    ]
)
