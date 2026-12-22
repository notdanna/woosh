// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh (metoo integration)

import Foundation

enum MetooServiceConstants {
    static let bonjourType = "_liquidremote._tcp"
    static let bonjourDomain = "local."
    static let defaultWebSocketPort: UInt16 = 8443
    static let defaultArtworkPort: UInt16 = 8444
}

enum MetooPlaybackState: String, Codable, Sendable, Equatable {
    case playing
    case paused
    case stopped
    case fastForwarding
    case rewinding
}

enum MetooRepeatMode: String, Codable, Sendable, Equatable {
    case off
    case one
    case all
}

struct MetooTrackPayload: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let artist: String
    let album: String
    let artworkUrl: String?
    let favorited: Bool?
    let sampleRate: Int?
    let bitRate: Int?
}

struct MetooAirPlayDevicePayload: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let selected: Bool
    let kind: String?
    let available: Bool?
}

struct MetooQueueTrackPayload: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let artist: String
    let album: String
    let duration: Double
    let trackNumber: Int
    let isCurrent: Bool
}

struct MetooPlaylistPayload: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let trackCount: Int
    let duration: Int
}

struct MetooPlayerStateData: Codable, Sendable, Equatable {
    let playbackState: MetooPlaybackState
    let volume: Int
    let position: Double
    let duration: Double
    let timestamp: TimeInterval
    let track: MetooTrackPayload?
    let currentDevice: String
    let airPlayDevices: [MetooAirPlayDevicePayload]
    let shuffleEnabled: Bool?
    let repeatMode: MetooRepeatMode?
    let currentPlaylistName: String?
    let queue: [MetooQueueTrackPayload]?
}

struct MetooServerEnvelope: Codable, Sendable, Equatable {
    let type: String
    let data: MetooPlayerStateData?
    let playlists: [MetooPlaylistPayload]?
    let searchQuery: String?
    let searchResults: [MetooQueueTrackPayload]?

    static func stateUpdate(_ data: MetooPlayerStateData) -> MetooServerEnvelope {
        MetooServerEnvelope(type: "state_update", data: data, playlists: nil, searchQuery: nil, searchResults: nil)
    }

    static func playlistsResponse(_ playlists: [MetooPlaylistPayload]) -> MetooServerEnvelope {
        MetooServerEnvelope(type: "playlists_response", data: nil, playlists: playlists, searchQuery: nil, searchResults: nil)
    }

    static func searchResponse(query: String, results: [MetooQueueTrackPayload]) -> MetooServerEnvelope {
        MetooServerEnvelope(type: "search_response", data: nil, playlists: nil, searchQuery: query, searchResults: results)
    }
}

struct MetooRemoteCommand: Codable, Sendable, Equatable {
    let action: String
    let value: Int?
    let position: Double?
    let deviceName: String?
    let playlistId: String?
    let trackId: String?
    let query: String?
    let url: String?
}
