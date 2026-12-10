// swift-tools-version:5.9
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh

import PackageDescription

let package = Package(
    name: "Woosh",
    platforms: [.macOS(.v14)],
    products: [
        .library(
            name: "Woosh",
            targets: ["Woosh"]
        )
    ],
    targets: [
        .target(
            name: "Woosh",
            path: "Sources/Woosh",
            exclude: ["main.swift"]
        )
    ]
)
