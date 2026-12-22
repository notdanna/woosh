// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh (metoo integration)

import AppKit
import SwiftUI

struct MetooRemoteSettings: View {
    @ObservedObject private var service = MetooBridgeService.shared
    @AppStorage(DefaultsKey.metooRemoteEnabled) private var enabled = true
    @State private var copiedAddress = false

    var body: some View {
        Form {
            Section {
                Toggle("Enable metoo Apple Music Bridge", isOn: $enabled)
                    .onChange(of: enabled) { _, _ in
                        MetooBridgeService.shared.syncWithPreferences()
                    }

                Text("Lets the metoo iOS app control Apple Music over local Wi-Fi (Bonjour + WebSocket), search your library instantaneously, and stream live Mac audio to your iPhone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if enabled {
                Section("Connection") {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)
                        Text(statusSummary)
                            .font(.callout)
                        Spacer()
                        Button("Restart") {
                            service.restart()
                        }
                        .controlSize(.small)
                    }

                    if let error = service.statusError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    LabeledContent("Connected Devices") {
                        Text(devicesText)
                            .foregroundStyle(service.connectedClientsCount > 0 ? .primary : .secondary)
                    }

                    if service.audioListenersCount > 0 {
                        LabeledContent("Live iPhone Audio") {
                            Text("Streaming AAC (192 kbps)")
                                .foregroundStyle(.green)
                        }
                    }

                    LabeledContent("Apple Music") {
                        Text(service.isMusicRunning ? "Open" : "Idle")
                            .foregroundStyle(service.isMusicRunning ? .primary : .secondary)
                    }

                    LabeledContent("Local IP Address") {
                        HStack(spacing: 8) {
                            Text(service.localIPAddress)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                            Button(copiedAddress ? "Copied" : "Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(service.localIPAddress, forType: .string)
                                copiedAddress = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    copiedAddress = false
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    LabeledContent("Ports") {
                        Text("WS \(service.webSocketPort) · HTTP \(service.artworkPort)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Library Cache") {
                    LabeledContent("Indexed Songs") {
                        Text("\(service.indexedTracksCount)")
                            .monospacedDigit()
                    }

                    LabeledContent("Cached Playlists") {
                        Text("\(service.cachedPlaylistsCount)")
                            .monospacedDigit()
                    }

                    HStack {
                        Text("Songs and 2×2 playlist artwork mosaics are cached in RAM for instant search on iOS.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Refresh Index") {
                            service.refreshLibraryIndexNow()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var statusColor: Color {
        if service.statusError != nil { return .red }
        if !service.isRunning { return .orange }
        return service.connectedClientsCount > 0 ? .green : .blue
    }

    private var statusSummary: String {
        if service.statusError != nil { return "Port conflict or listener error" }
        if !service.isRunning { return "Starting bridge…" }
        return service.connectedClientsCount > 0 ? "Connected" : "Ready on local network"
    }

    private var devicesText: String {
        switch service.connectedClientsCount {
        case 0: return "None"
        case 1: return "1 iPhone"
        default: return "\(service.connectedClientsCount) devices"
        }
    }
}
