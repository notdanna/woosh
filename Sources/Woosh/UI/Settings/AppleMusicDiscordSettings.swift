// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh

import SwiftUI

struct AppleMusicDiscordSettings: View {
    @ObservedObject private var service = AppleMusicDiscordService.shared

    @AppStorage(DefaultsKey.appleMusicDiscordEnabled) private var enabled = true
    @AppStorage(DefaultsKey.appleMusicDiscordClientID) private var clientID = ""
    @State private var draftClientID = ""

    var body: some View {
        Form {
            Section {
                Toggle("Enable Apple Music Rich Presence", isOn: $enabled)
                    .onChange(of: enabled) { _, _ in
                        AppleMusicDiscordService.shared.syncWithPreferences()
                    }

                Text("Automatically shows your current Apple Music track on Discord using system playback notifications with near-zero background usage.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if enabled {
                Section("Status") {
                    statusRow

                    if service.automationNeedsConsent {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Automation access for Music was denied, so the exact playback timestamp cannot be read after seeking. Song titles and covers still work.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Open Automation Settings…") {
                                Permissions.shared.openAutomationSettings()
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.top, 2)
                    }
                }
            }

            Section("Discord Application") {
                HStack(spacing: 8) {
                    TextField("Client ID (default: \(DiscordMusicPresenceSupport.defaultClientID))",
                              text: $draftClientID)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { applyClientID() }

                    Button("Apply") {
                        applyClientID()
                    }
                    .disabled(!isDraftValid || draftClientID.trimmingCharacters(in: .whitespacesAndNewlines) == clientID)

                    if !clientID.isEmpty {
                        Button("Reset") {
                            draftClientID = ""
                            clientID = ""
                            AppleMusicDiscordService.shared.syncWithPreferences()
                        }
                    }
                }

                if !isDraftValid {
                    Text("Client ID must be a 15–25 digit numeric Discord Application ID, or leave empty for the default.")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text("Leave blank to use the default Apple Music Discord ID (\(DiscordMusicPresenceSupport.defaultClientID)), or paste your own Application ID from the Discord Developer Portal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            draftClientID = clientID
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.callout)
            Spacer()
            Button("Refresh") {
                AppleMusicDiscordService.shared.refreshNow()
            }
            .controlSize(.small)
        }
    }

    private var isDraftValid: Bool {
        DiscordMusicPresenceSupport.isValidCustomClientID(draftClientID)
    }

    private var statusColor: Color {
        switch service.status {
        case .playing: return .green
        case .paused, .waitingForPlayback: return .secondary
        case .discordNotConnected: return .orange
        case .disabled: return .secondary
        }
    }

    private var statusText: String {
        switch service.status {
        case .disabled:
            return "Disabled"
        case .waitingForPlayback:
            return "Waiting for Apple Music playback"
        case .paused:
            return "Paused (activity hidden)"
        case let .discordNotConnected(track):
            return "Playing \"\(track)\" — Discord not connected"
        case let .playing(title, artist, _):
            if artist.isEmpty {
                return "Sharing: \(title)"
            }
            return "Sharing: \(title) — \(artist)"
        }
    }

    private func applyClientID() {
        let trimmed = draftClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DiscordMusicPresenceSupport.isValidCustomClientID(trimmed) else { return }
        clientID = trimmed
        AppleMusicDiscordService.shared.syncWithPreferences()
    }
}
