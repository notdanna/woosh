// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh

import Foundation

/// Pure logic and protocol encoding for Apple Music Discord Rich Presence.
enum DiscordMusicPresenceSupport {
    static let defaultClientID = "861702238472241162"
    static let musicBundleID = "com.apple.Music"
    static let discordBundleIDs: Set<String> = [
        "com.hnc.Discord",
        "com.hnc.DiscordPTB",
        "com.hnc.DiscordCanary",
        "com.hnc.DiscordDevelopment",
    ]

    enum PlaybackState: String, Equatable {
        case playing
        case paused
        case stopped
        case unknown

        init(rawNotificationState raw: String?) {
            switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "playing": self = .playing
            case "paused": self = .paused
            case "stopped": self = .stopped
            default: self = .unknown
            }
        }
    }

    struct TrackSnapshot: Equatable {
        let state: PlaybackState
        let title: String
        let artist: String
        let album: String
        let durationSeconds: Double
        let persistentID: String
        let storeID: String

        var trackKey: String {
            if !persistentID.isEmpty { return "pid:\(persistentID)" }
            if !storeID.isEmpty { return "sid:\(storeID)" }
            return "\(title.lowercased())|\(artist.lowercased())|\(album.lowercased())"
        }
    }

    struct ArtworkMetadata: Equatable {
        let trackID: String
        let albumArtworkURL: String
        let artistArtworkURL: String
        let shareURL: String
        let songLinkURL: String
    }

    enum IPCOpcode: UInt32 {
        case handshake = 0
        case frame = 1
        case close = 2
        case ping = 3
        case pong = 4
    }

    static func sanitizedClientID(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count >= 15,
              trimmed.count <= 25,
              trimmed.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 48 && $0.value <= 57 }) else {
            return defaultClientID
        }
        return trimmed
    }

    static func isValidCustomClientID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return trimmed.count >= 15
            && trimmed.count <= 25
            && trimmed.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 48 && $0.value <= 57 }
    }

    static func parseNotificationUserInfo(_ userInfo: [AnyHashable: Any]) -> TrackSnapshot? {
        let state = PlaybackState(rawNotificationState: userInfo["Player State"] as? String)
        let title = ((userInfo["Name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = ((userInfo["Artist"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let album = ((userInfo["Album"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let durationSeconds: Double
        if let totalMs = (userInfo["Total Time"] as? NSNumber)?.doubleValue, totalMs > 0 {
            durationSeconds = totalMs / 1000.0
        } else {
            durationSeconds = 0
        }

        let persistentID: String
        if let str = userInfo["Persistent ID"] as? String {
            persistentID = str.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let num = userInfo["Persistent ID"] as? NSNumber {
            persistentID = num.stringValue
        } else {
            persistentID = ""
        }

        let storeID: String
        if let str = userInfo["Store ID"] as? String {
            storeID = str.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let num = userInfo["Store ID"] as? NSNumber {
            storeID = num.stringValue
        } else {
            storeID = ""
        }

        if state == .playing && title.isEmpty {
            return nil
        }

        return TrackSnapshot(
            state: state,
            title: title,
            artist: artist,
            album: album,
            durationSeconds: durationSeconds,
            persistentID: persistentID,
            storeID: storeID
        )
    }

    /// Parses `<state>\t<positionSeconds>\t<durationSeconds>\t<title>\t<artist>\t<album>\t<persistentID>`.
    static func parseAppleScriptStateOutput(_ raw: String) -> (snapshot: TrackSnapshot, positionSeconds: Double)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.components(separatedBy: "\t")
        guard parts.count >= 7 else { return nil }

        let state = PlaybackState(rawNotificationState: parts[0])
        let position = Double(parts[1].replacingOccurrences(of: ",", with: ".")) ?? 0
        let duration = Double(parts[2].replacingOccurrences(of: ",", with: ".")) ?? 0
        let title = parts[3].trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
        let album = parts[5].trimmingCharacters(in: .whitespacesAndNewlines)
        let persistentID = parts[6].trimmingCharacters(in: .whitespacesAndNewlines)

        if state == .playing && title.isEmpty {
            return nil
        }

        let snapshot = TrackSnapshot(
            state: state,
            title: title,
            artist: artist,
            album: album,
            durationSeconds: max(0, duration),
            persistentID: persistentID,
            storeID: ""
        )
        return (snapshot, max(0, position))
    }

    static func playbackTimestamps(positionSeconds: Double,
                                   durationSeconds: Double,
                                   now: Date = Date()) -> (startUnix: Int64, endUnix: Int64?) {
        let clampedPosition = max(0, positionSeconds)
        let startDate = now.addingTimeInterval(-clampedPosition)
        let startUnix = Int64(startDate.timeIntervalSince1970.rounded())
        guard durationSeconds > 1 else {
            return (startUnix, nil)
        }
        let endDate = startDate.addingTimeInterval(durationSeconds)
        return (startUnix, Int64(endDate.timeIntervalSince1970.rounded()))
    }

    static func shouldPublishUpdate(previousTrackKey: String?,
                                    previousStartUnix: Int64?,
                                    currentTrackKey: String,
                                    currentStartUnix: Int64,
                                    toleranceSeconds: Int64 = 3) -> Bool {
        guard previousTrackKey == currentTrackKey,
              let previousStartUnix else {
            return true
        }
        return abs(currentStartUnix - previousStartUnix) > toleranceSeconds
    }

    static func storefrontCountryCode(locale: Locale = .current) -> String {
        let code = locale.region?.identifier.uppercased() ?? "US"
        if code.count == 2, code.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) {
            return code
        }
        return "US"
    }

    static func resolvedArtworkURL(_ template: String, size: Int = 512) -> String {
        guard !template.isEmpty else { return "" }
        let s = "\(max(64, size))"
        return template
            .replacingOccurrences(of: "{w}", with: s)
            .replacingOccurrences(of: "{h}", with: s)
    }

    static func songLinkURL(trackID: String) -> String {
        let trimmed = trackID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 48 && $0.value <= 57 }) else {
            return ""
        }
        return "https://song.link/i/\(trimmed)"
    }

    static func appleMediaSongSearchURL(artist: String,
                                        album: String,
                                        track: String,
                                        storefront: String) -> URL? {
        let query = [artist, album, track]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "tools.applemediaservices.com"
        components.path = "/api/apple-media/music/\(storefront)/search.json"
        components.queryItems = [
            URLQueryItem(name: "types", value: "songs"),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "term", value: query),
        ]
        return components.url
    }

    static func appleMediaArtistSearchURL(artist: String, storefront: String) -> URL? {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "tools.applemediaservices.com"
        components.path = "/api/apple-media/music/\(storefront)/search.json"
        components.queryItems = [
            URLQueryItem(name: "types", value: "artists"),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "term", value: trimmed),
        ]
        return components.url
    }

    static func itunesSongSearchURL(artist: String,
                                    album: String,
                                    track: String,
                                    storefront: String) -> URL? {
        let query = [artist, album, track]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "itunes.apple.com"
        components.path = "/search"
        components.queryItems = [
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "country", value: storefront),
            URLQueryItem(name: "term", value: query),
        ]
        return components.url
    }

    private struct AppleMediaSongResponse: Decodable {
        struct Song: Decodable {
            struct Attributes: Decodable {
                struct Artwork: Decodable { let url: String? }
                let url: String?
                let artwork: Artwork?
            }
            let id: String?
            let attributes: Attributes?
        }
        struct SongsContainer: Decodable { let data: [Song]? }
        let songs: SongsContainer?
    }

    private struct AppleMediaArtistResponse: Decodable {
        struct Artist: Decodable {
            struct Attributes: Decodable {
                struct Artwork: Decodable { let url: String? }
                let artwork: Artwork?
            }
            let attributes: Attributes?
        }
        struct ArtistsContainer: Decodable { let data: [Artist]? }
        let artists: ArtistsContainer?
    }

    private struct ITunesSearchResponse: Decodable {
        struct Result: Decodable {
            let trackId: Int64?
            let artworkUrl100: String?
            let trackViewUrl: String?
        }
        let results: [Result]?
    }

    static func parseAppleMediaSongResponse(_ data: Data) -> (id: String, albumArtworkURL: String, shareURL: String)? {
        guard let decoded = try? JSONDecoder().decode(AppleMediaSongResponse.self, from: data),
              let first = decoded.songs?.data?.first else { return nil }
        let id = first.id ?? ""
        let artwork = resolvedArtworkURL(first.attributes?.artwork?.url ?? "", size: 512)
        let shareURL = first.attributes?.url ?? ""
        guard !artwork.isEmpty || !shareURL.isEmpty || !id.isEmpty else { return nil }
        return (id, artwork, shareURL)
    }

    static func parseAppleMediaArtistResponse(_ data: Data) -> String? {
        guard let decoded = try? JSONDecoder().decode(AppleMediaArtistResponse.self, from: data),
              let template = decoded.artists?.data?.first?.attributes?.artwork?.url,
              !template.isEmpty else { return nil }
        return resolvedArtworkURL(template, size: 512)
    }

    static func parseITunesSearchResponse(_ data: Data) -> (id: String, albumArtworkURL: String, shareURL: String)? {
        guard let decoded = try? JSONDecoder().decode(ITunesSearchResponse.self, from: data),
              let first = decoded.results?.first else { return nil }
        let id = first.trackId.map(String.init) ?? ""
        let rawArtwork = first.artworkUrl100 ?? ""
        let artwork = rawArtwork.replacingOccurrences(of: "100x100bb", with: "512x512bb")
        let shareURL = first.trackViewUrl ?? ""
        guard !artwork.isEmpty || !shareURL.isEmpty || !id.isEmpty else { return nil }
        return (id, artwork, shareURL)
    }

    // MARK: - Discord IPC wire format

    /// Encodes a Discord RPC IPC frame: `[UInt32 opcode LE][UInt32 length LE][JSON UTF-8]`.
    static func encodeIPCFrame(opcode: IPCOpcode, payload: Data) -> Data {
        var data = Data(capacity: 8 + payload.count)
        var op = opcode.rawValue.littleEndian
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &op) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    static func decodeIPCFrameHeader(_ header: Data) -> (opcode: UInt32, length: UInt32)? {
        guard header.count >= 8 else { return nil }
        let op = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        let len = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
        return (UInt32(littleEndian: op), UInt32(littleEndian: len))
    }

    static func buildHandshakePayload(clientID: String) -> Data? {
        let dict: [String: Any] = [
            "v": 1,
            "client_id": clientID,
        ]
        return try? JSONSerialization.data(withJSONObject: dict)
    }

    static func buildSetActivityPayload(pid: Int32,
                                        nonce: String,
                                        track: TrackSnapshot,
                                        metadata: ArtworkMetadata?,
                                        startUnix: Int64,
                                        endUnix: Int64?) -> Data? {
        var activity: [String: Any] = [
            // Activity type 2 = Listening; status_display_type 1 = STATE (renders "Listening to <Artist>").
            "type": 2,
            "status_display_type": 1,
            "details": rpcString(track.title, fallback: "Apple Music"),
        ]

        let stateText = !track.artist.isEmpty
            ? track.artist
            : (!track.album.isEmpty ? track.album : "Apple Music")
        activity["state"] = rpcString(stateText, fallback: "Apple Music")

        var timestamps: [String: Any] = ["start": startUnix]
        if let endUnix {
            timestamps["end"] = endUnix
        }
        activity["timestamps"] = timestamps

        var assets: [String: Any] = [
            "large_image": (metadata?.albumArtworkURL.isEmpty == false) ? metadata!.albumArtworkURL : "applemusic",
            "small_image": (metadata?.artistArtworkURL.isEmpty == false) ? metadata!.artistArtworkURL : "play",
        ]
        if !track.album.isEmpty {
            assets["large_text"] = rpcString(track.album, fallback: "Apple Music")
        }
        if !track.artist.isEmpty {
            assets["small_text"] = rpcString(track.artist, fallback: "Apple Music")
        }
        activity["assets"] = assets

        var buttons: [[String: String]] = []
        if let share = metadata?.shareURL, isSafeButtonURL(share) {
            buttons.append(["label": "Listen on Apple Music", "url": share])
        }
        if let link = metadata?.songLinkURL, isSafeButtonURL(link) {
            buttons.append(["label": "View on SongLink", "url": link])
        }
        if !buttons.isEmpty {
            activity["buttons"] = Array(buttons.prefix(2))
        }

        let envelope: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": pid,
                "activity": activity,
            ],
            "nonce": nonce,
        ]
        return try? JSONSerialization.data(withJSONObject: envelope)
    }

    static func buildClearActivityPayload(pid: Int32, nonce: String) -> Data? {
        let envelope: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": pid,
            ],
            "nonce": nonce,
        ]
        return try? JSONSerialization.data(withJSONObject: envelope)
    }

    /// Discord RPC rejects strings under 2 bytes (`>= 2 && <= 128`).
    static func rpcString(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = trimmed.isEmpty ? fallback : trimmed
        let clamped = String(source.prefix(128))
        return clamped.count == 1 ? clamped + " " : clamped
    }

    static func isSafeButtonURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              raw.count <= 512 else { return false }
        return true
    }

    static func ipcSocketPaths(environment: [String: String],
                               home: String,
                               fallbackTmp: String = "/tmp") -> [String] {
        var baseDirs: [String] = []
        for key in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
            if let dir = environment[key], !dir.isEmpty {
                let normalized = (dir as NSString).standardizingPath
                if !baseDirs.contains(normalized) {
                    baseDirs.append(normalized)
                }
            }
        }
        let sandboxedAppContainer = (home as NSString)
            .appendingPathComponent("Library/Containers/com.hnc.Discord/Data/tmp")
        for extra in [fallbackTmp, sandboxedAppContainer] {
            if !baseDirs.contains(extra) {
                baseDirs.append(extra)
            }
        }

        var paths: [String] = []
        for dir in baseDirs {
            for index in 0..<10 {
                paths.append((dir as NSString).appendingPathComponent("discord-ipc-\(index)"))
            }
        }
        return paths
    }
}
