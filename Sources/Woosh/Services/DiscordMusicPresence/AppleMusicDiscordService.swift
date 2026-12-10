// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh

import AppKit
import Combine
import Foundation

/// Event-driven Apple Music → Discord Rich Presence bridge.
///
/// Uses zero background polling timers: reacts exclusively to macOS
/// DistributedNotificationCenter events from Apple Music, NSWorkspace app
/// launch/termination events, and system wake notifications.
final class AppleMusicDiscordService: ObservableObject {
    static let shared = AppleMusicDiscordService()

    enum Status: Equatable {
        case disabled
        case waitingForPlayback
        case discordNotConnected(track: String)
        case paused
        case playing(title: String, artist: String, album: String)
    }

    @Published private(set) var isRunning = false
    @Published private(set) var status: Status = .disabled
    @Published private(set) var automationNeedsConsent = false

    private let workQueue = DispatchQueue(label: "com.woosh.apple-music-discord", qos: .utility)
    private let ipc = DiscordIPCClient()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private var distributedObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    private var eventGeneration: UInt64 = 0
    private var lastPublishedTrackKey: String?
    private var lastPublishedStartUnix: Int64?
    private var lastPublishedClientID: String?
    private var cachedNotificationTrack: DiscordMusicPresenceSupport.TrackSnapshot?

    private var songCache: [String: (id: String, albumArtworkURL: String, shareURL: String)] = [:]
    private var songCacheOrder: [String] = []
    private var artistCache: [String: String] = [:]
    private var artistCacheOrder: [String] = []
    private let maxCacheEntries = 128

    private init() {}

    func syncWithPreferences() {
        let defaults = UserDefaults.standard
        let wanted = AppFeature.appleMusicDiscord.isAvailable
            && defaults.bool(forKey: DefaultsKey.appleMusicDiscordEnabled)

        if wanted {
            let needsStart = !isRunning
            if needsStart {
                start()
            } else {
                refreshOnClientConfigChange()
            }
        } else {
            stop()
        }
    }

    func refreshNow() {
        guard isRunning else { return }
        workQueue.async { [weak self] in
            self?.syncCurrentMusicState(forcePublish: true)
        }
    }

    func stop() {
        if let observer = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedObserver = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let observer = launchObserver {
            wsCenter.removeObserver(observer)
            launchObserver = nil
        }
        if let observer = terminateObserver {
            wsCenter.removeObserver(observer)
            terminateObserver = nil
        }
        if let observer = wakeObserver {
            wsCenter.removeObserver(observer)
            wakeObserver = nil
        }

        if isRunning {
            isRunning = false
        }
        publishStatus(.disabled, automationDenied: false)

        workQueue.async { [weak self] in
            guard let self else { return }
            self.eventGeneration &+= 1
            self.clearPresenceAndResetState(disconnect: true)
        }
    }

    // MARK: - Lifecycle

    private func start() {
        guard !isRunning else { return }
        isRunning = true
        publishStatus(.waitingForPlayback)

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let info = notification.userInfo ?? [:]
            self.workQueue.async { [weak self] in
                self?.handlePlayerInfoNotification(info)
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        launchObserver = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleWorkspaceAppEvent(notification, launched: true)
        }

        terminateObserver = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleWorkspaceAppEvent(notification, launched: false)
        }

        wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.workQueue.async { [weak self] in
                self?.syncCurrentMusicState(forcePublish: true)
            }
        }

        workQueue.async { [weak self] in
            self?.syncCurrentMusicState(forcePublish: true)
        }
    }

    private func refreshOnClientConfigChange() {
        workQueue.async { [weak self] in
            guard let self else { return }
            let currentID = self.configuredClientID()
            if self.lastPublishedClientID != nil, self.lastPublishedClientID != currentID {
                self.ipc.clearActivity(pid: ProcessInfo.processInfo.processIdentifier)
                self.ipc.disconnect()
                self.lastPublishedTrackKey = nil
                self.lastPublishedStartUnix = nil
                self.lastPublishedClientID = nil
                self.syncCurrentMusicState(forcePublish: true)
            }
        }
    }

    private func handleWorkspaceAppEvent(_ notification: Notification, launched: Bool) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let bundleID = app?.bundleIdentifier ?? ""
        let isMusic = bundleID == DiscordMusicPresenceSupport.musicBundleID
        let isDiscord = DiscordMusicPresenceSupport.discordBundleIDs.contains(bundleID)
        guard isMusic || isDiscord else { return }

        workQueue.async { [weak self] in
            guard let self else { return }
            if launched {
                if isDiscord {
                    // Delay slightly so Discord has time to bind discord-ipc-0 after launch.
                    self.workQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.syncCurrentMusicState(forcePublish: true)
                    }
                } else {
                    self.syncCurrentMusicState(forcePublish: false)
                }
            } else {
                if isMusic {
                    self.cachedNotificationTrack = nil
                    self.clearPresenceAndResetState(disconnect: true)
                    self.publishStatus(.waitingForPlayback)
                } else if isDiscord {
                    self.ipc.disconnect()
                    self.lastPublishedTrackKey = nil
                    self.lastPublishedStartUnix = nil
                    self.lastPublishedClientID = nil
                    if let cached = self.cachedNotificationTrack, cached.state == .playing {
                        self.publishStatus(.discordNotConnected(track: cached.title))
                    } else {
                        self.publishStatus(.waitingForPlayback)
                    }
                }
            }
        }
    }

    // MARK: - Event handling (workQueue)

    private func handlePlayerInfoNotification(_ userInfo: [AnyHashable: Any]) {
        guard let track = DiscordMusicPresenceSupport.parseNotificationUserInfo(userInfo) else {
            return
        }
        cachedNotificationTrack = track

        if track.state != .playing {
            eventGeneration &+= 1
            clearPresenceAndResetState(disconnect: true)
            publishStatus(track.state == .paused ? .paused : .waitingForPlayback)
            return
        }

        eventGeneration &+= 1
        let gen = eventGeneration
        publishPlaying(track: track, positionOverride: nil, forcePublish: false, generation: gen)
    }

    private func syncCurrentMusicState(forcePublish: Bool) {
        guard isMusicRunning() else {
            cachedNotificationTrack = nil
            clearPresenceAndResetState(disconnect: true)
            publishStatus(.waitingForPlayback)
            return
        }

        guard let probed = queryMusicViaAppleEvents() else {
            if let cached = cachedNotificationTrack, cached.state == .playing {
                eventGeneration &+= 1
                publishPlaying(track: cached,
                               positionOverride: 0,
                               forcePublish: forcePublish,
                               generation: eventGeneration)
            }
            return
        }

        cachedNotificationTrack = probed.snapshot
        if probed.snapshot.state != .playing {
            eventGeneration &+= 1
            clearPresenceAndResetState(disconnect: true)
            publishStatus(probed.snapshot.state == .paused ? .paused : .waitingForPlayback)
            return
        }

        eventGeneration &+= 1
        publishPlaying(track: probed.snapshot,
                       positionOverride: probed.positionSeconds,
                       forcePublish: forcePublish,
                       generation: eventGeneration)
    }

    private func publishPlaying(track: DiscordMusicPresenceSupport.TrackSnapshot,
                                positionOverride: Double?,
                                forcePublish: Bool,
                                generation: UInt64) {
        guard generation == eventGeneration else { return }

        guard isDiscordReachable() else {
            clearPresenceAndResetState(disconnect: true)
            publishStatus(.discordNotConnected(track: track.title))
            return
        }

        var effectiveTrack = track
        let positionSeconds: Double
        if let positionOverride {
            positionSeconds = positionOverride
        } else if let probed = queryMusicViaAppleEvents() {
            guard generation == eventGeneration else { return }
            if probed.snapshot.state != .playing {
                clearPresenceAndResetState(disconnect: true)
                publishStatus(probed.snapshot.state == .paused ? .paused : .waitingForPlayback)
                return
            }
            positionSeconds = probed.positionSeconds
            if effectiveTrack.durationSeconds <= 0, probed.snapshot.durationSeconds > 0 {
                effectiveTrack = DiscordMusicPresenceSupport.TrackSnapshot(
                    state: effectiveTrack.state,
                    title: effectiveTrack.title,
                    artist: effectiveTrack.artist,
                    album: effectiveTrack.album,
                    durationSeconds: probed.snapshot.durationSeconds,
                    persistentID: effectiveTrack.persistentID,
                    storeID: effectiveTrack.storeID
                )
            }
        } else {
            positionSeconds = 0
        }

        let clientID = configuredClientID()
        let timestamps = DiscordMusicPresenceSupport.playbackTimestamps(
            positionSeconds: positionSeconds,
            durationSeconds: effectiveTrack.durationSeconds
        )

        if !forcePublish,
           lastPublishedClientID == clientID,
           ipc.isConnected,
           !DiscordMusicPresenceSupport.shouldPublishUpdate(
               previousTrackKey: lastPublishedTrackKey,
               previousStartUnix: lastPublishedStartUnix,
               currentTrackKey: effectiveTrack.trackKey,
               currentStartUnix: timestamps.startUnix
           ) {
            return
        }

        let metadata = fetchMetadata(for: effectiveTrack)
        guard generation == eventGeneration else { return }

        guard let payload = DiscordMusicPresenceSupport.buildSetActivityPayload(
            pid: ProcessInfo.processInfo.processIdentifier,
            nonce: UUID().uuidString,
            track: effectiveTrack,
            metadata: metadata,
            startUnix: timestamps.startUnix,
            endUnix: timestamps.endUnix
        ) else { return }

        if ipc.sendActivity(payload, clientID: clientID) {
            lastPublishedTrackKey = effectiveTrack.trackKey
            lastPublishedStartUnix = timestamps.startUnix
            lastPublishedClientID = clientID
            publishStatus(.playing(title: effectiveTrack.title,
                                   artist: effectiveTrack.artist,
                                   album: effectiveTrack.album))
        } else {
            lastPublishedTrackKey = nil
            lastPublishedStartUnix = nil
            lastPublishedClientID = nil
            publishStatus(.discordNotConnected(track: effectiveTrack.title))
        }
    }

    private func clearPresenceAndResetState(disconnect: Bool) {
        if ipc.isConnected {
            ipc.clearActivity(pid: ProcessInfo.processInfo.processIdentifier)
            if disconnect {
                ipc.disconnect()
            }
        }
        lastPublishedTrackKey = nil
        lastPublishedStartUnix = nil
        lastPublishedClientID = nil
    }

    // MARK: - Apple Music probe (single-shot via Apple Events on playback events only)

    private func isMusicRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == DiscordMusicPresenceSupport.musicBundleID
        }
    }

    private func isDiscordReachable() -> Bool {
        let running = NSWorkspace.shared.runningApplications.contains {
            guard let id = $0.bundleIdentifier else { return false }
            return DiscordMusicPresenceSupport.discordBundleIDs.contains(id)
        }
        if running { return true }
        let paths = DiscordMusicPresenceSupport.ipcSocketPaths(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser.path
        )
        return paths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    private func queryMusicViaAppleEvents() -> (snapshot: DiscordMusicPresenceSupport.TrackSnapshot, positionSeconds: Double)? {
        let script = """
        tell application "Music"
            set sep to character id 9
            set pState to (player state as text)
            if pState is not "playing" then
                return pState & sep & "0" & sep & "0" & sep & "" & sep & "" & sep & "" & sep & ""
            end if
            set pPos to player position
            set tDur to duration of current track
            set tName to name of current track
            set tArtist to artist of current track
            set tAlbum to album of current track
            set tID to persistent ID of current track
            return pState & sep & pPos & sep & tDur & sep & tName & sep & tArtist & sep & tAlbum & sep & tID
        end tell
        """
        let result = BoundedProcessRunner.run(
            "/usr/bin/osascript",
            ["-e", script],
            timeout: 2.5,
            maxOutputBytes: 16_384
        )
        let text = String(decoding: result.output, as: UTF8.self)
        if result.status != 0 {
            if text.contains("-1743") {
                publishStatus(nil, automationDenied: true)
            }
            return nil
        }
        publishStatus(nil, automationDenied: false)
        return DiscordMusicPresenceSupport.parseAppleScriptStateOutput(text)
    }

    // MARK: - Metadata & bounded cache

    private func fetchMetadata(for track: DiscordMusicPresenceSupport.TrackSnapshot) -> DiscordMusicPresenceSupport.ArtworkMetadata? {
        let songKey = "\(track.artist.lowercased())|\(track.album.lowercased())|\(track.title.lowercased())"
        let artistKey = track.artist.lowercased()
        let storefront = DiscordMusicPresenceSupport.storefrontCountryCode()

        var songInfo = songCache[songKey]
        if songInfo == nil {
            if let url = DiscordMusicPresenceSupport.appleMediaSongSearchURL(
                artist: track.artist,
                album: track.album,
                track: track.title,
                storefront: storefront),
               let data = fetchSync(url),
               let parsed = DiscordMusicPresenceSupport.parseAppleMediaSongResponse(data) {
                songInfo = parsed
            } else if let itunesURL = DiscordMusicPresenceSupport.itunesSongSearchURL(
                artist: track.artist,
                album: track.album,
                track: track.title,
                storefront: storefront),
                let data = fetchSync(itunesURL),
                let parsed = DiscordMusicPresenceSupport.parseITunesSearchResponse(data) {
                songInfo = parsed
            }
            if let songInfo {
                insertSongCache(songInfo, forKey: songKey)
            }
        }

        var artistArtwork = artistCache[artistKey] ?? ""
        if artistArtwork.isEmpty, !artistKey.isEmpty {
            if let url = DiscordMusicPresenceSupport.appleMediaArtistSearchURL(
                artist: track.artist,
                storefront: storefront),
               let data = fetchSync(url),
               let parsed = DiscordMusicPresenceSupport.parseAppleMediaArtistResponse(data) {
                artistArtwork = parsed
                insertArtistCache(parsed, forKey: artistKey)
            }
        }

        let trackID = !track.storeID.isEmpty ? track.storeID : (songInfo?.id ?? "")
        let songLink = DiscordMusicPresenceSupport.songLinkURL(trackID: trackID)
        return DiscordMusicPresenceSupport.ArtworkMetadata(
            trackID: trackID,
            albumArtworkURL: songInfo?.albumArtworkURL ?? "",
            artistArtworkURL: artistArtwork,
            shareURL: songInfo?.shareURL ?? "",
            songLinkURL: songLink
        )
    }

    private func fetchSync(_ url: URL) -> Data? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Data?
        let task = session.dataTask(with: url) { data, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                result = data
            }
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 6.5) == .timedOut {
            task.cancel()
            return nil
        }
        return result
    }

    private func insertSongCache(_ value: (id: String, albumArtworkURL: String, shareURL: String),
                                 forKey key: String) {
        if songCache[key] == nil {
            songCacheOrder.append(key)
            if songCacheOrder.count > maxCacheEntries {
                let evicted = songCacheOrder.removeFirst()
                songCache.removeValue(forKey: evicted)
            }
        }
        songCache[key] = value
    }

    private func insertArtistCache(_ value: String, forKey key: String) {
        if artistCache[key] == nil {
            artistCacheOrder.append(key)
            if artistCacheOrder.count > maxCacheEntries {
                let evicted = artistCacheOrder.removeFirst()
                artistCache.removeValue(forKey: evicted)
            }
        }
        artistCache[key] = value
    }

    private func configuredClientID() -> String {
        DiscordMusicPresenceSupport.sanitizedClientID(
            UserDefaults.standard.string(forKey: DefaultsKey.appleMusicDiscordClientID)
        )
    }

    private func publishStatus(_ newStatus: Status?, automationDenied: Bool? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let newStatus, self.status != newStatus {
                self.status = newStatus
            }
            if let automationDenied, self.automationNeedsConsent != automationDenied {
                self.automationNeedsConsent = automationDenied
            }
        }
    }
}
