// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh (metoo integration)

import AppKit
import Foundation
import ImageIO
import ScriptingBridge

// MARK: - Pure-Swift ScriptingBridge Protocols for Apple Music

@objc private protocol MetooSBGeneric {
    @objc optional func exists() -> Bool
    @objc optional func playOnce(_ once: Bool)
}

@objc private protocol MetooMusicAppProtocol: MetooSBGeneric {
    @objc optional var isRunning: Bool { get }
    @objc optional var playerState: AEKeyword { get }
    @objc optional var soundVolume: Int { get }
    @objc optional func setSoundVolume(_ value: Int)
    @objc optional var playerPosition: Double { get }
    @objc optional func setPlayerPosition(_ value: Double)
    @objc optional var shuffleEnabled: Bool { get }
    @objc optional func setShuffleEnabled(_ value: Bool)
    @objc optional var songRepeat: AEKeyword { get }
    @objc optional func setSongRepeat(_ value: AEKeyword)
    @objc optional var currentTrack: SBObject { get }
    @objc optional var currentPlaylist: SBObject { get }
    @objc optional func setCurrentAirPlayDevices(_ value: [SBObject])
    @objc optional func AirPlayDevices() -> SBElementArray
    @objc optional func playlists() -> SBElementArray
    @objc optional func run()
    @objc optional func playpause()
    @objc optional func nextTrack()
    @objc optional func backTrack()
}

@objc private protocol MetooMusicTrackProtocol: MetooSBGeneric {
    @objc optional var persistentID: String { get }
    @objc optional var databaseID: Int { get }
    @objc optional var name: String { get }
    @objc optional var artist: String { get }
    @objc optional var album: String { get }
    @objc optional var duration: Double { get }
    @objc optional var trackNumber: Int { get }
    @objc optional var favorited: Bool { get }
    @objc optional func setFavorited(_ value: Bool)
    @objc optional var sampleRate: Int { get }
    @objc optional var bitRate: Int { get }
    @objc optional func artworks() -> SBElementArray
}

@objc private protocol MetooMusicPlaylistProtocol: MetooSBGeneric {
    @objc optional var persistentID: String { get }
    @objc optional var name: String { get }
    @objc optional var visible: Bool { get }
    @objc optional var specialKind: AEKeyword { get }
    @objc optional var duration: Int { get }
    @objc optional func tracks() -> SBElementArray
    @objc optional func artworks() -> SBElementArray
    @objc optional func searchFor(_ for_: String, only: AEKeyword) -> AnyObject?
}

@objc private protocol MetooMusicArtworkProtocol: MetooSBGeneric {
    @objc optional var rawData: AnyObject? { get }
    @objc optional var data: AnyObject? { get }
}

@objc private protocol MetooMusicAirPlayDeviceProtocol: MetooSBGeneric {
    @objc optional var name: String { get }
    @objc optional func setSelected(_ value: Bool)
}

// MARK: - Snapshot & Transfer Structs

struct MetooMusicSnapshot {
    var isRunning = false
    var playbackState = "stopped"
    var volume = 50
    var position = 0.0
    var duration = 0.0
    var shuffleEnabled = false
    var repeatMode = "off"
    var trackID: String?
    var trackName: String?
    var trackArtist: String?
    var trackAlbum: String?
    var trackFavorited = false
    var trackSampleRate = 0
    var trackBitRate = 0
    var currentPlaylistName: String?
}

// MARK: - FourCharCode Helpers

private func fourChar(_ s: String) -> AEKeyword {
    var result: UInt32 = 0
    for byte in s.utf8.prefix(4) {
        result = (result << 8) | UInt32(byte)
    }
    return result
}

private enum MusicAECode {
    static let playing = fourChar("kPSP")
    static let paused = fourChar("kPSp")
    static let fastForwarding = fourChar("kPSF")
    static let rewinding = fourChar("kPSR")

    static let repeatOff = fourChar("kRpO")
    static let repeatOne = fourChar("kRp1")
    static let repeatAll = fourChar("kAll")

    static let kindComputer = fourChar("kAPC")
    static let kindHomePod = fourChar("kAPH")
    static let kindAppleTV = fourChar("kAPT")
    static let kindAirPort = fourChar("kAPX")
    static let kindBluetooth = fourChar("kAPB")
    static let kindTV = fourChar("kAPV")
    static let kindAirPlay = fourChar("kAPO")

    static let specialLibrary = fourChar("kSpL")
    static let specialMusic = fourChar("kSpZ")
    static let specialFolder = fourChar("kSpF")

    static let searchAll = fourChar("kAll")
    static let searchAlbums = fourChar("kSrL")
}

// MARK: - ScriptingBridge Error Delegate (prevents uncaught ObjC exceptions on AppleEvent errors)

private final class MetooSBErrorDelegate: NSObject, SBApplicationDelegate {
    func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: Error) -> Any? {
        return nil
    }
}

// MARK: - Pure-Swift ScriptingBridge Client

final class MetooScriptingBridge {
    private static let musicBundleID = "com.apple.Music"
    private var rawApp: SBApplication?
    private let sbDelegate = MetooSBErrorDelegate()

    private func musicApp(launchingIfNeeded: Bool) -> MetooMusicAppProtocol? {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.musicBundleID).isEmpty
        if !running && !launchingIfNeeded {
            return nil
        }
        if rawApp == nil {
            let app = SBApplication(bundleIdentifier: Self.musicBundleID)
            app?.timeout = 90 // 1.5s in 1/60s ticks
            app?.delegate = sbDelegate
            rawApp = app
        }
        guard let raw = rawApp else { return nil }
        let typed = unsafeBitCast(raw as AnyObject, to: MetooMusicAppProtocol.self)
        if launchingIfNeeded && !raw.isRunning {
            typed.run?()
        }
        return typed
    }

    private func stripPrefix(_ value: String, prefix: String) -> String {
        value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
    }

    private func aeCode(from value: Any) -> AEKeyword {
        if let num = value as? NSNumber {
            return num.uint32Value
        }
        if let desc = value as? NSAppleEventDescriptor {
            return desc.enumCodeValue
        }
        return 0
    }

    private func playbackStateString(_ code: AEKeyword) -> String {
        switch code {
        case MusicAECode.playing: return "playing"
        case MusicAECode.paused: return "paused"
        case MusicAECode.fastForwarding: return "fastForwarding"
        case MusicAECode.rewinding: return "rewinding"
        default: return "stopped"
        }
    }

    private func repeatModeString(_ code: AEKeyword) -> String {
        switch code {
        case MusicAECode.repeatOne: return "one"
        case MusicAECode.repeatAll: return "all"
        default: return "off"
        }
    }

    private func airPlayKindString(_ code: AEKeyword) -> String {
        switch code {
        case MusicAECode.kindComputer: return "computer"
        case MusicAECode.kindHomePod: return "homepod"
        case MusicAECode.kindAppleTV: return "appletv"
        case MusicAECode.kindAirPort: return "airport"
        case MusicAECode.kindBluetooth: return "bluetooth"
        case MusicAECode.kindTV: return "tv"
        case MusicAECode.kindAirPlay: return "airplay"
        default: return "unknown"
        }
    }

    private func stableTrackID(for track: MetooMusicTrackProtocol) -> String {
        if let pid = track.persistentID, !pid.isEmpty, pid != "0000000000000000" {
            return "music:track:\(pid)"
        }
        if let dbID = track.databaseID, dbID > 0 {
            return "music:db:\(dbID)"
        }
        let fallback = "\(track.name ?? "")|\(track.artist ?? "")|\(track.album ?? "")"
        return "music:meta:\(abs(fallback.hashValue))"
    }

    private func trackPayload(from obj: SBObject, currentPID: String?) -> MetooQueueTrackPayload {
        let trk = unsafeBitCast(obj as AnyObject, to: MetooMusicTrackProtocol.self)
        let pid = trk.persistentID ?? ""
        return MetooQueueTrackPayload(
            id: stableTrackID(for: trk),
            name: trk.name ?? "",
            artist: trk.artist ?? "",
            album: trk.album ?? "",
            duration: trk.duration ?? 0,
            trackNumber: trk.trackNumber ?? 0,
            isCurrent: currentPID != nil && !pid.isEmpty && pid == currentPID
        )
    }

    // MARK: - Fast Snapshot

    func fetchFastSnapshot() -> MetooMusicSnapshot {
        var snapshot = MetooMusicSnapshot()
        guard let app = musicApp(launchingIfNeeded: false), rawApp?.isRunning == true else {
            return snapshot
        }

        snapshot.isRunning = true
        snapshot.playbackState = playbackStateString(app.playerState ?? 0)
        snapshot.volume = app.soundVolume ?? 50
        snapshot.position = app.playerPosition ?? 0
        snapshot.shuffleEnabled = app.shuffleEnabled ?? false
        snapshot.repeatMode = repeatModeString(app.songRepeat ?? 0)

        if let trkObj = app.currentTrack {
            let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
            if trk.exists?() == true {
                snapshot.trackID = stableTrackID(for: trk)
                snapshot.trackName = trk.name ?? ""
                snapshot.trackArtist = trk.artist ?? ""
                snapshot.trackAlbum = trk.album ?? ""
                snapshot.duration = trk.duration ?? 0
                snapshot.trackFavorited = trk.favorited ?? false
                snapshot.trackSampleRate = trk.sampleRate ?? 0
                snapshot.trackBitRate = trk.bitRate ?? 0
            }
        }

        if let plObj = app.currentPlaylist {
            let pl = unsafeBitCast(plObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
            if pl.exists?() == true {
                snapshot.currentPlaylistName = pl.name
            }
        }

        return snapshot
    }

    // MARK: - AirPlay Devices (Bulk KVC)

    func fetchAirPlayDevices() -> [MetooAirPlayDevicePayload] {
        guard let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              let devices = app.AirPlayDevices?() else {
            return []
        }

        let supportsAudio = devices.array(byApplying: NSSelectorFromString("supportsAudio"))
        let names = devices.array(byApplying: NSSelectorFromString("name"))
        let pids = devices.array(byApplying: NSSelectorFromString("persistentID"))
        let selectedFlags = devices.array(byApplying: NSSelectorFromString("selected"))
        let availableFlags = devices.array(byApplying: NSSelectorFromString("available"))
        let kinds = devices.array(byApplying: NSSelectorFromString("kind"))

        var result: [MetooAirPlayDevicePayload] = []
        result.reserveCapacity(names.count)

        for i in 0..<names.count {
            let audio = (i < supportsAudio.count) ? ((supportsAudio[i] as? NSNumber)?.boolValue ?? true) : true
            if !audio { continue }
            let pid = (i < pids.count ? (pids[i] as? String) : nil) ?? "\(i)"
            let name = (names[i] as? String) ?? "Speaker"
            let selected = (i < selectedFlags.count) ? ((selectedFlags[i] as? NSNumber)?.boolValue ?? false) : false
            let available = (i < availableFlags.count) ? ((availableFlags[i] as? NSNumber)?.boolValue ?? true) : true
            let kindCode = (i < kinds.count) ? aeCode(from: kinds[i]) : 0

            result.append(
                MetooAirPlayDevicePayload(
                    id: "dev_\(pid)",
                    name: name,
                    selected: selected,
                    kind: airPlayKindString(kindCode),
                    available: available
                )
            )
        }
        return result
    }

    // MARK: - Context Queue (Bulk KVC)

    func fetchQueue(forCurrentTrackID trackID: String?) -> [MetooQueueTrackPayload] {
        guard let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              let plObj = app.currentPlaylist else {
            return []
        }

        let pl = unsafeBitCast(plObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
        guard pl.exists?() == true, let tracks = pl.tracks?() else { return [] }

        let currentPID = trackID.map { stripPrefix($0, prefix: "music:track:") }
        let kind = pl.specialKind ?? 0
        let isHugeLibrary = (kind == MusicAECode.specialLibrary || kind == MusicAECode.specialMusic)

        if !isHugeLibrary {
            let count = tracks.count
            guard count > 0 else { return [] }

            let allPIDs = tracks.array(byApplying: NSSelectorFromString("persistentID"))
            var currentIdx = 0
            if let currentPID {
                for (i, entry) in allPIDs.enumerated() {
                    if let pid = entry as? String, pid == currentPID {
                        currentIdx = i
                        break
                    }
                }
            }

            let startIdx = max(0, currentIdx - 3)
            let endIdx = min(count, startIdx + 25)
            var list: [MetooQueueTrackPayload] = []
            list.reserveCapacity(endIdx - startIdx)

            if count <= 300 {
                let names = tracks.array(byApplying: NSSelectorFromString("name"))
                let artists = tracks.array(byApplying: NSSelectorFromString("artist"))
                let albums = tracks.array(byApplying: NSSelectorFromString("album"))
                let durations = tracks.array(byApplying: NSSelectorFromString("duration"))
                let numbers = tracks.array(byApplying: NSSelectorFromString("trackNumber"))

                for i in startIdx..<endIdx {
                    let pid = (i < allPIDs.count ? allPIDs[i] as? String : nil) ?? ""
                    list.append(
                        MetooQueueTrackPayload(
                            id: pid.isEmpty ? "music:idx:\(i)" : "music:track:\(pid)",
                            name: (i < names.count ? names[i] as? String : nil) ?? "",
                            artist: (i < artists.count ? artists[i] as? String : nil) ?? "",
                            album: (i < albums.count ? albums[i] as? String : nil) ?? "",
                            duration: (i < durations.count ? (durations[i] as? NSNumber)?.doubleValue : nil) ?? 0,
                            trackNumber: (i < numbers.count ? (numbers[i] as? NSNumber)?.intValue : nil) ?? 0,
                            isCurrent: currentPID != nil && !pid.isEmpty && pid == currentPID
                        )
                    )
                }
            } else {
                for i in startIdx..<endIdx {
                    if let obj = tracks.object(at: i) as? SBObject {
                        list.append(trackPayload(from: obj, currentPID: currentPID))
                    }
                }
            }
            return list
        } else {
            guard let trkObj = app.currentTrack else { return [] }
            let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
            guard let album = trk.album, !album.isEmpty else { return [] }

            let rawSearch = pl.searchFor?(album, only: MusicAECode.searchAlbums)
            let matches = normalizeSearchObjects(rawSearch)
            var list: [MetooQueueTrackPayload] = []
            for obj in matches.prefix(25) {
                let item = trackPayload(from: obj, currentPID: currentPID)
                if item.album == album {
                    list.append(item)
                }
            }
            return list
        }
    }

    // MARK: - Playlists & Full Library Bulk Index

    func fetchPlaylists() -> [MetooPlaylistPayload] {
        guard let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              let playlists = app.playlists?() else {
            return []
        }

        let visibles = playlists.array(byApplying: NSSelectorFromString("visible"))
        let kinds = playlists.array(byApplying: NSSelectorFromString("specialKind"))
        let pids = playlists.array(byApplying: NSSelectorFromString("persistentID"))
        let names = playlists.array(byApplying: NSSelectorFromString("name"))
        let durations = playlists.array(byApplying: NSSelectorFromString("duration"))

        var result: [MetooPlaylistPayload] = []
        result.reserveCapacity(names.count)

        for i in 0..<names.count {
            let visible = (i < visibles.count) ? ((visibles[i] as? NSNumber)?.boolValue ?? true) : true
            if !visible { continue }
            let kind = (i < kinds.count) ? aeCode(from: kinds[i]) : 0
            if kind == MusicAECode.specialLibrary || kind == MusicAECode.specialFolder || kind == MusicAECode.specialMusic {
                continue
            }
            let pid = (i < pids.count ? pids[i] as? String : nil) ?? "\(i)"
            let name = (names[i] as? String) ?? "Playlist"
            let duration = (i < durations.count ? (durations[i] as? NSNumber)?.intValue : nil) ?? 0
            var trackCount = 0
            if let plObj = playlists.object(at: i) as? SBObject {
                let pl = unsafeBitCast(plObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
                trackCount = pl.tracks?().count ?? 0
            }
            result.append(
                MetooPlaylistPayload(
                    id: "music:playlist:\(pid)",
                    name: name,
                    trackCount: trackCount,
                    duration: duration
                )
            )
        }
        return result
    }

    func fetchAllLibraryTracks() -> [MetooQueueTrackPayload] {
        guard let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              let playlists = app.playlists?() else {
            return []
        }

        let previousTimeout = rawApp?.timeout ?? 90
        rawApp?.timeout = 12 * 60
        defer { rawApp?.timeout = previousTimeout }

        let kinds = playlists.array(byApplying: NSSelectorFromString("specialKind"))
        var libraryObj: SBObject?
        for i in 0..<kinds.count {
            let kind = aeCode(from: kinds[i])
            if kind == MusicAECode.specialMusic {
                libraryObj = playlists.object(at: i) as? SBObject
                break
            }
            if kind == MusicAECode.specialLibrary && libraryObj == nil {
                libraryObj = playlists.object(at: i) as? SBObject
            }
        }
        if libraryObj == nil, playlists.count > 0 {
            libraryObj = playlists.object(at: 0) as? SBObject
        }
        guard let libObj = libraryObj else { return [] }
        let library = unsafeBitCast(libObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
        guard let tracks = library.tracks?() else { return [] }

        let pids = tracks.array(byApplying: NSSelectorFromString("persistentID"))
        let names = tracks.array(byApplying: NSSelectorFromString("name"))
        let artists = tracks.array(byApplying: NSSelectorFromString("artist"))
        let albums = tracks.array(byApplying: NSSelectorFromString("album"))
        let durations = tracks.array(byApplying: NSSelectorFromString("duration"))
        let numbers = tracks.array(byApplying: NSSelectorFromString("trackNumber"))

        let count = min(pids.count, names.count)
        var results: [MetooQueueTrackPayload] = []
        results.reserveCapacity(count)

        for i in 0..<count {
            guard let pid = pids[i] as? String, !pid.isEmpty,
                  let name = names[i] as? String, !name.isEmpty else {
                continue
            }
            results.append(
                MetooQueueTrackPayload(
                    id: "music:track:\(pid)",
                    name: name,
                    artist: (i < artists.count ? artists[i] as? String : nil) ?? "",
                    album: (i < albums.count ? albums[i] as? String : nil) ?? "",
                    duration: (i < durations.count ? (durations[i] as? NSNumber)?.doubleValue : nil) ?? 0,
                    trackNumber: (i < numbers.count ? (numbers[i] as? NSNumber)?.intValue : nil) ?? 0,
                    isCurrent: false
                )
            )
        }
        return results
    }

    // MARK: - Artwork & 2x2 Playlist Mosaics

    func currentArtworkJPEGData() -> (trackID: String, data: Data)? {
        guard let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              let trkObj = app.currentTrack else {
            return nil
        }
        let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
        guard trk.exists?() == true else { return nil }
        let tid = stableTrackID(for: trk)
        guard let cg = cgImage(fromTrack: trk, maxPixelSize: 720),
              let jpeg = encodeJPEG(cg, quality: 0.78) else {
            return nil
        }
        return (tid, jpeg)
    }

    func playlistThumbnailJPEGData(forPlaylistID playlistID: String) -> Data? {
        guard let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              !playlistID.isEmpty,
              let playlists = app.playlists?() else {
            return nil
        }

        let targetPID = stripPrefix(playlistID, prefix: "music:playlist:")
        let pids = playlists.array(byApplying: NSSelectorFromString("persistentID"))
        guard let idx = pids.firstIndex(where: { ($0 as? String) == targetPID }),
              let plObj = playlists.object(at: idx) as? SBObject else {
            return nil
        }

        let pl = unsafeBitCast(plObj as AnyObject, to: MetooMusicPlaylistProtocol.self)

        // 1. Check direct playlist artwork first (in case Apple Music exposes one)
        if let plArts = pl.artworks?(), plArts.count > 0,
           let artObj = plArts.object(at: 0) as? SBObject {
            let art = unsafeBitCast(artObj as AnyObject, to: MetooMusicArtworkProtocol.self)
            if let rawBytes = extractRawArtworkBytes(from: art),
               let cg = decodeCGThumbnail(from: rawBytes, maxPixelSize: 160),
               let jpeg = encodeJPEG(cg, quality: 0.72) {
                return jpeg
            }
        }

        // 2. Compose crisp 160x160 2x2 mosaic from up to 4 distinct albums
        guard let tracks = pl.tracks?(), tracks.count > 0 else { return nil }
        let albums = tracks.array(byApplying: NSSelectorFromString("album"))
        var seenAlbums = Set<String>()
        var candidateIndices: [Int] = []
        let scanLimit = min(tracks.count, 80)

        for i in 0..<scanLimit where candidateIndices.count < 8 {
            let alb = (i < albums.count ? albums[i] as? String : nil) ?? ""
            let key = alb.isEmpty ? "idx_\(i)" : alb.lowercased()
            if seenAlbums.insert(key).inserted {
                candidateIndices.append(i)
            }
        }

        var tiles: [CGImage] = []
        for idx in candidateIndices {
            if tiles.count >= 4 { break }
            if let trkObj = tracks.object(at: idx) as? SBObject {
                let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
                if let img = cgImage(fromTrack: trk, maxPixelSize: 96) {
                    tiles.append(img)
                }
            }
        }

        guard !tiles.isEmpty else { return nil }
        if tiles.count < 4 {
            if let firstIdx = candidateIndices.first,
               let trkObj = tracks.object(at: firstIdx) as? SBObject {
                let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
                if let single = cgImage(fromTrack: trk, maxPixelSize: 160) {
                    return encodeJPEG(single, quality: 0.72)
                }
            }
            return encodeJPEG(tiles[0], quality: 0.72)
        }

        let canvasSize = 160
        let half: CGFloat = 80
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: canvasSize,
            height: canvasSize,
            bitsPerComponent: 8,
            bytesPerRow: canvasSize * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return encodeJPEG(tiles[0], quality: 0.72)
        }

        ctx.interpolationQuality = .high
        let rects = [
            CGRect(x: 0, y: half, width: half, height: half),
            CGRect(x: half, y: half, width: half, height: half),
            CGRect(x: 0, y: 0, width: half, height: half),
            CGRect(x: half, y: 0, width: half, height: half)
        ]

        for t in 0..<4 {
            let tile = tiles[t]
            let dst = rects[t]
            ctx.saveGState()
            ctx.clip(to: dst)
            let iw = CGFloat(tile.width)
            let ih = CGFloat(tile.height)
            if iw > 0 && ih > 0 {
                let scale = max(dst.width / iw, dst.height / ih)
                let drawW = iw * scale
                let drawH = ih * scale
                let drawRect = CGRect(
                    x: dst.origin.x + (dst.width - drawW) / 2.0,
                    y: dst.origin.y + (dst.height - drawH) / 2.0,
                    width: drawW,
                    height: drawH
                )
                ctx.draw(tile, in: drawRect)
            }
            ctx.restoreGState()
        }

        guard let composite = ctx.makeImage() else { return nil }
        return encodeJPEG(composite, quality: 0.72)
    }

    private func cgImage(fromTrack track: MetooMusicTrackProtocol, maxPixelSize: Int) -> CGImage? {
        guard let arts = track.artworks?(), arts.count > 0,
              let artObj = arts.object(at: 0) as? SBObject else {
            return nil
        }
        let art = unsafeBitCast(artObj as AnyObject, to: MetooMusicArtworkProtocol.self)
        guard let rawBytes = extractRawArtworkBytes(from: art) else { return nil }
        return decodeCGThumbnail(from: rawBytes, maxPixelSize: maxPixelSize)
    }

    private func extractRawArtworkBytes(from artwork: MetooMusicArtworkProtocol) -> Data? {
        if let rawVal = artwork.rawData, let bytes = extractBytes(fromDynamicArtworkValue: rawVal) {
            return bytes
        }
        if let dataVal = artwork.data, let bytes = extractBytes(fromDynamicArtworkValue: dataVal) {
            return bytes
        }
        return nil
    }

    private func extractBytes(fromDynamicArtworkValue value: AnyObject?) -> Data? {
        guard let value else { return nil }
        if let data = value as? Data, data.count >= 4 {
            return data
        }
        if let nsData = value as? NSData, nsData.length >= 4 {
            return nsData as Data
        }
        if let desc = value as? NSAppleEventDescriptor, desc.data.count >= 4 {
            return desc.data
        }
        if let image = value as? NSImage, let tiff = image.tiffRepresentation, tiff.count >= 4 {
            return tiff
        }
        return nil
    }

    private func decodeCGThumbnail(from rawData: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }

    private func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest), outData.length > 0 else { return nil }
        return outData as Data
    }

    // MARK: - Playback & Selection Commands

    func playPause() { musicApp(launchingIfNeeded: true)?.playpause?() }
    func nextTrack() { musicApp(launchingIfNeeded: true)?.nextTrack?() }
    func previousTrack() { musicApp(launchingIfNeeded: true)?.backTrack?() }

    func setVolume(_ volume: Int) {
        musicApp(launchingIfNeeded: true)?.setSoundVolume?(max(0, min(100, volume)))
    }

    func seek(toPosition position: Double) {
        musicApp(launchingIfNeeded: true)?.setPlayerPosition?(max(0, position))
    }

    func toggleShuffle() {
        guard let app = musicApp(launchingIfNeeded: true) else { return }
        let current = app.shuffleEnabled ?? false
        app.setShuffleEnabled?(!current)
    }

    func cycleRepeat() {
        guard let app = musicApp(launchingIfNeeded: true) else { return }
        switch app.songRepeat ?? MusicAECode.repeatOff {
        case MusicAECode.repeatOff: app.setSongRepeat?(MusicAECode.repeatAll)
        case MusicAECode.repeatAll: app.setSongRepeat?(MusicAECode.repeatOne)
        default: app.setSongRepeat?(MusicAECode.repeatOff)
        }
    }

    func toggleFavorite() {
        guard let app = musicApp(launchingIfNeeded: false),
              let trkObj = app.currentTrack else { return }
        let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
        if trk.exists?() == true {
            trk.setFavorited?(!(trk.favorited ?? false))
        }
    }

    func selectAirPlayDevice(named deviceName: String) {
        guard let app = musicApp(launchingIfNeeded: true),
              let devices = app.AirPlayDevices?() else { return }
        let names = devices.array(byApplying: NSSelectorFromString("name"))
        guard let idx = names.firstIndex(where: { ($0 as? String) == deviceName }),
              let devObj = devices.object(at: idx) as? SBObject else {
            return
        }
        app.setCurrentAirPlayDevices?([devObj])
        let typed = unsafeBitCast(devObj as AnyObject, to: MetooMusicAirPlayDeviceProtocol.self)
        typed.setSelected?(true)
    }

    func playPlaylist(withID playlistID: String) {
        guard let app = musicApp(launchingIfNeeded: true),
              let playlists = app.playlists?() else { return }
        let targetPID = stripPrefix(playlistID, prefix: "music:playlist:")
        let pids = playlists.array(byApplying: NSSelectorFromString("persistentID"))
        guard let idx = pids.firstIndex(where: { ($0 as? String) == targetPID }),
              let plObj = playlists.object(at: idx) as? SBObject else {
            return
        }
        let pl = unsafeBitCast(plObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
        pl.playOnce?(false)
    }

    func playTrack(withID trackID: String) {
        guard let app = musicApp(launchingIfNeeded: true) else { return }
        let targetPID = stripPrefix(trackID, prefix: "music:track:")
        if let trkObj = findTrack(withPersistentID: targetPID, in: app) {
            let trk = unsafeBitCast(trkObj as AnyObject, to: MetooMusicTrackProtocol.self)
            trk.playOnce?(false)
        }
    }

    func trackInfo(forTrackID trackID: String) -> MetooQueueTrackPayload? {
        guard let app = musicApp(launchingIfNeeded: false), rawApp?.isRunning == true else { return nil }
        let targetPID = stripPrefix(trackID, prefix: "music:track:")
        guard let trkObj = findTrack(withPersistentID: targetPID, in: app) else { return nil }
        return trackPayload(from: trkObj, currentPID: nil)
    }

    func searchLibraryFallback(query: String, limit: Int) -> [MetooQueueTrackPayload] {
        guard !query.isEmpty,
              let app = musicApp(launchingIfNeeded: false),
              rawApp?.isRunning == true,
              let playlists = app.playlists?() else {
            return []
        }

        let kinds = playlists.array(byApplying: NSSelectorFromString("specialKind"))
        var libraryObj: SBObject?
        for i in 0..<kinds.count {
            let k = aeCode(from: kinds[i])
            if k == MusicAECode.specialMusic {
                libraryObj = playlists.object(at: i) as? SBObject
                break
            }
            if k == MusicAECode.specialLibrary && libraryObj == nil {
                libraryObj = playlists.object(at: i) as? SBObject
            }
        }
        guard let libObj = libraryObj else { return [] }
        let lib = unsafeBitCast(libObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
        let raw = lib.searchFor?(query, only: MusicAECode.searchAll)
        let matches = normalizeSearchObjects(raw)
        return matches.prefix(max(1, limit)).map { trackPayload(from: $0, currentPID: nil) }
    }

    private func findTrack(withPersistentID targetPID: String, in app: MetooMusicAppProtocol) -> SBObject? {
        guard !targetPID.isEmpty else { return nil }
        let predicate = NSPredicate(format: "persistentID == %@", targetPID)

        if let curObj = app.currentPlaylist {
            let cur = unsafeBitCast(curObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
            if cur.exists?() == true, let tracks = cur.tracks?() {
                let matches = tracks.filtered(using: predicate)
                if let candidate = matches.first as? SBObject {
                    let trk = unsafeBitCast(candidate as AnyObject, to: MetooMusicTrackProtocol.self)
                    if trk.exists?() == true, trk.persistentID == targetPID {
                        return candidate
                    }
                }
            }
        }

        if let playlists = app.playlists?() {
            let kinds = playlists.array(byApplying: NSSelectorFromString("specialKind"))
            for i in 0..<kinds.count {
                let k = aeCode(from: kinds[i])
                if k == MusicAECode.specialMusic || k == MusicAECode.specialLibrary,
                   let plObj = playlists.object(at: i) as? SBObject {
                    let pl = unsafeBitCast(plObj as AnyObject, to: MetooMusicPlaylistProtocol.self)
                    if let tracks = pl.tracks?() {
                        let matches = tracks.filtered(using: predicate)
                        if let candidate = matches.first as? SBObject {
                            let trk = unsafeBitCast(candidate as AnyObject, to: MetooMusicTrackProtocol.self)
                            if trk.exists?() == true, trk.persistentID == targetPID {
                                return candidate
                            }
                        }
                    }
                }
            }
        }
        return nil
    }

    private func normalizeSearchObjects(_ raw: AnyObject?) -> [SBObject] {
        guard let raw else { return [] }
        if let arr = raw as? [SBObject] {
            return arr
        }
        if let nsArr = raw as? NSArray {
            return nsArr.compactMap { $0 as? SBObject }
        }
        if let single = raw as? SBObject {
            return [single]
        }
        return []
    }
}
