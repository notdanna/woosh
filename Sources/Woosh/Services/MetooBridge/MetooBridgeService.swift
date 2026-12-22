// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh (metoo integration)

import Combine
import Darwin
import Foundation
import Network

/// Native Apple Music remote bridge for the metoo iOS client integrated into Woosh.
/// Runs zero polling timers: reacts to DistributedNotificationCenter events, exposes
/// WebSocket (:8443 + Bonjour _liquidremote._tcp) and HTTP (:8444) endpoints, caches
/// the Music library & 2x2 playlist mosaics in RAM, and streams live audio on demand.
final class MetooBridgeService: ObservableObject {
    static let shared = MetooBridgeService()

    @Published private(set) var isRunning = false
    @Published private(set) var isMusicRunning = false
    @Published private(set) var connectedClientsCount = 0
    @Published private(set) var audioListenersCount = 0
    @Published private(set) var localIPAddress: String = MetooAddressHelper.localIPv4Address() ?? "127.0.0.1"
    @Published private(set) var indexedTracksCount = 0
    @Published private(set) var cachedPlaylistsCount = 0
    @Published private(set) var statusError: String?

    let webSocketPort: UInt16 = MetooServiceConstants.defaultWebSocketPort
    let artworkPort: UInt16 = MetooServiceConstants.defaultArtworkPort

    private struct IndexedTrack {
        let track: MetooQueueTrackPayload
        let foldedName: String
        let foldedArtist: String
        let foldedAlbum: String
        let searchBlob: String
    }

    private enum ArtworkLookupResult {
        case found(data: Data, etag: String)
        case notModified(etag: String)
        case notFound
    }

    // Queues & Locks
    private let bridgeQueue = DispatchQueue(label: "com.woosh.metoo.scripting", qos: .userInteractive)
    private let indexingQueue = DispatchQueue(label: "com.woosh.metoo.indexing", qos: .utility)
    private let networkQueue = DispatchQueue(label: "com.woosh.metoo.network", qos: .userInitiated)
    private let cacheLock = NSLock()
    private let artworkLock = NSLock()

    // Dedicated ScriptingBridge instances so background indexing never blocks playback commands
    private let bridge = MetooScriptingBridge()
    private let indexBridge = MetooScriptingBridge()

    // Listeners & Sockets
    private var wsListener: NWListener?
    private var httpListener: NWListener?
    private var activeClients: [ObjectIdentifier: NWConnection] = [:]
    private var distributedObserver: NSObjectProtocol?
    private var indexRefreshTimer: DispatchSourceTimer?

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // State & Caches
    private var stateCache: MetooPlayerStateData?
    private var libraryIndex: [IndexedTrack] = []
    private var cachedPlaylists: [MetooPlaylistPayload] = []
    private var lastLibraryIndexTime: Date = .distantPast
    private var lastPlaylistsFetchTime: Date = .distantPast
    private var isIndexingLibrary = false
    private var isRefreshingPlaylists = false

    private var cachedArtworkTrackID: String?
    private var cachedArtworkData: Data?
    private var cachedPlaylistThumbnails: [String: Data] = [:]
    private var missingPlaylistThumbnails: Set<String> = []

    private var cachedAirPlayDevices: [MetooAirPlayDevicePayload] = []
    private var lastAirPlayFetchTime: Date = .distantPast
    private var cachedQueueContextKey: String?
    private var cachedContextQueue: [MetooQueueTrackPayload] = []
    private var pendingSlowRefreshWork: DispatchWorkItem?
    private var lastCommandTimestamp: Date = .distantPast

    private var userQueue: [MetooQueueTrackPayload] = []
    private var trackLookupCache: [String: MetooQueueTrackPayload] = [:]
    private var lastKnownTrackID: String?
    private var lastDequeuedTrackID: String?

    private init() {
        MetooAudioStreamServer.shared.onListenersCountChanged = { [weak self] count in
            self?.audioListenersCount = count
        }
    }

    // MARK: - Woosh FeatureRuntime Lifecycle

    func syncWithPreferences() {
        let wanted = AppFeature.metooRemote.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.metooRemoteEnabled)
        if wanted {
            start()
        } else {
            stop()
        }
    }

    func restart() {
        stop()
        syncWithPreferences()
    }

    func refreshLibraryIndexNow() {
        guard isRunning else { return }
        refreshPlaylistsCache(force: true)
        refreshLibraryIndex(force: true)
    }

    private func start() {
        guard wsListener == nil && httpListener == nil else { return }

        localIPAddress = MetooAddressHelper.localIPv4Address() ?? "127.0.0.1"
        statusError = nil

        if distributedObserver == nil {
            distributedObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.Music.playerInfo"),
                object: nil,
                queue: nil
            ) { [weak self] notification in
                self?.handlePlayerNotification(notification)
            }
        }

        startWebSocketListener()
        startHTTPListener()
        schedulePeriodicCacheRefresh()

        refreshState(forceFullRefresh: true)
        indexingQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.refreshPlaylistsCache(force: true)
            self?.refreshLibraryIndex(force: true)
        }
    }

    private func stop() {
        if let observer = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedObserver = nil
        }

        indexRefreshTimer?.cancel()
        indexRefreshTimer = nil
        pendingSlowRefreshWork?.cancel()
        pendingSlowRefreshWork = nil

        MetooAudioStreamServer.shared.stopAll()

        networkQueue.async { [weak self] in
            guard let self else { return }
            self.wsListener?.cancel()
            self.wsListener = nil
            self.httpListener?.cancel()
            self.httpListener = nil
            for conn in self.activeClients.values {
                conn.cancel()
            }
            self.activeClients.removeAll()
            DispatchQueue.main.async {
                self.connectedClientsCount = 0
                self.audioListenersCount = 0
                self.isRunning = false
                self.statusError = nil
            }
        }
    }

    // MARK: - WebSocket Listener + Bonjour

    private func startWebSocketListener() {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        do {
            let port = NWEndpoint.Port(rawValue: webSocketPort) ?? .any
            let listener = try NWListener(using: parameters, on: port)

            var txtRecord = NWTXTRecord()
            txtRecord["artworkPort"] = "\(artworkPort)"
            txtRecord["version"] = "1"
            if let ipv4 = MetooAddressHelper.localIPv4Address() {
                txtRecord["ipv4"] = ipv4
            }
            let hostName = Host.current().localizedName ?? "Mac"
            listener.service = NWListener.Service(
                name: hostName,
                type: MetooServiceConstants.bonjourType,
                domain: MetooServiceConstants.bonjourDomain,
                txtRecord: txtRecord.data
            )

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.statusError = nil
                        self.localIPAddress = MetooAddressHelper.localIPv4Address() ?? "127.0.0.1"
                    case .failed(let error):
                        self.isRunning = false
                        self.statusError = error.localizedDescription
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.acceptWebSocketClient(connection)
            }

            listener.start(queue: networkQueue)
            wsListener = listener
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusError = error.localizedDescription
            }
        }
    }

    private func acceptWebSocketClient(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeClients[key] = connection
        updateClientCount()

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let instant = self.instantCachedState() {
                    self.send(envelope: .stateUpdate(instant), to: connection)
                }
                self.refreshState { fresh in
                    self.send(envelope: .stateUpdate(fresh), to: connection)
                }
                self.receiveNextWebSocketMessage(on: connection)
            case .failed, .cancelled:
                self.activeClients.removeValue(forKey: key)
                self.updateClientCount()
            default:
                break
            }
        }

        connection.start(queue: networkQueue)
    }

    private func receiveNextWebSocketMessage(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if let data = content, !data.isEmpty {
                let opcode = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
                if opcode == .text || opcode == .binary || opcode == nil {
                    self.handleIncomingPayload(data, from: connection)
                }
            }
            if error == nil && connection.state == .ready {
                self.receiveNextWebSocketMessage(on: connection)
            } else if error != nil {
                let key = ObjectIdentifier(connection)
                self.activeClients.removeValue(forKey: key)
                self.updateClientCount()
            }
        }
    }

    private func handleIncomingPayload(_ data: Data, from connection: NWConnection) {
        guard let command = try? decoder.decode(MetooRemoteCommand.self, from: data) else {
            return
        }
        handleCommand(command) { [weak self] responseEnvelope in
            self?.send(envelope: responseEnvelope, to: connection)
        }
    }

    private func broadcast(envelope: MetooServerEnvelope) {
        guard let data = try? encoder.encode(envelope) else { return }
        networkQueue.async { [weak self] in
            guard let self, !self.activeClients.isEmpty else { return }
            for conn in self.activeClients.values where conn.state == .ready {
                self.sendRawData(data, to: conn)
            }
        }
    }

    private func send(envelope: MetooServerEnvelope, to connection: NWConnection) {
        guard let data = try? encoder.encode(envelope) else { return }
        networkQueue.async { [weak self] in
            self?.sendRawData(data, to: connection)
        }
    }

    private func sendRawData(_ data: Data, to connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "ws-text", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func updateClientCount() {
        let count = activeClients.count
        DispatchQueue.main.async {
            self.connectedClientsCount = count
        }
    }

    // MARK: - HTTP Server (Artwork, 2x2 Playlist Mosaics & Live AAC Stream)

    private func startHTTPListener() {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.serviceClass = .interactiveVoice
        parameters.allowLocalEndpointReuse = true

        do {
            let port = NWEndpoint.Port(rawValue: artworkPort) ?? .any
            let listener = try NWListener(using: parameters, on: port)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handleHTTPConnection(connection)
            }
            listener.start(queue: networkQueue)
            httpListener = listener
        } catch {
            // Non-fatal
        }
    }

    private func handleHTTPConnection(_ connection: NWConnection) {
        connection.start(queue: networkQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, error in
            guard error == nil, let data, let requestText = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let lines = requestText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                connection.cancel()
                return
            }

            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else {
                self.sendHTTPResponse(status: "400 Bad Request", headers: [:], body: nil, over: connection)
                return
            }

            let method = String(parts[0])
            let rawPath = String(parts[1])
            let pathComponents = rawPath.split(separator: "?", maxSplits: 1)
            let pathOnly = pathComponents.first.map(String.init) ?? rawPath
            var requestedID: String?
            if pathComponents.count > 1,
               let comps = URLComponents(string: "http://localhost\(rawPath)"),
               let idItem = comps.queryItems?.first(where: { $0.name == "id" })?.value {
                requestedID = idItem.removingPercentEncoding ?? idItem
            }

            guard method == "GET" else {
                self.sendHTTPResponse(status: "405 Method Not Allowed", headers: [:], body: nil, over: connection)
                return
            }

            if pathOnly == "/audio/stream" {
                MetooAudioStreamServer.shared.attachClient(connection)
                return
            }

            var ifNoneMatch: String?
            for line in lines.dropFirst() {
                if line.lowercased().hasPrefix("if-none-match:") {
                    ifNoneMatch = line.dropFirst("if-none-match:".count).trimmingCharacters(in: .whitespaces)
                    break
                }
            }

            if pathOnly == "/artwork/playlist" || pathOnly == "/artwork/playlist.jpg" {
                guard let playlistID = requestedID, !playlistID.isEmpty else {
                    self.sendHTTPResponse(status: "400 Bad Request", headers: [:], body: nil, over: connection)
                    return
                }
                self.playlistThumbnail(forPlaylistID: playlistID, matchingETag: ifNoneMatch) { result in
                    self.writeArtworkResult(result, cacheControl: "public, max-age=3600", over: connection)
                }
                return
            }

            guard pathOnly == "/artwork/current" || pathOnly == "/artwork/current.jpg" else {
                self.sendHTTPResponse(status: "404 Not Found", headers: [:], body: nil, over: connection)
                return
            }

            self.currentArtwork(requestedTrackID: requestedID, matchingETag: ifNoneMatch) { result in
                self.writeArtworkResult(result, cacheControl: "no-cache", over: connection)
            }
        }
    }

    private func writeArtworkResult(_ result: ArtworkLookupResult, cacheControl: String, over connection: NWConnection) {
        switch result {
        case .notModified(let etag):
            sendHTTPResponse(
                status: "304 Not Modified",
                headers: ["ETag": etag, "Cache-Control": cacheControl],
                body: nil,
                over: connection
            )
        case .found(let jpegData, let etag):
            sendHTTPResponse(
                status: "200 OK",
                headers: [
                    "Content-Type": "image/jpeg",
                    "Content-Length": "\(jpegData.count)",
                    "ETag": etag,
                    "Cache-Control": cacheControl
                ],
                body: jpegData,
                over: connection
            )
        case .notFound:
            sendHTTPResponse(
                status: "404 Not Found",
                headers: ["Cache-Control": cacheControl],
                body: nil,
                over: connection
            )
        }
    }

    private func sendHTTPResponse(
        status: String,
        headers: [String: String],
        body: Data?,
        over connection: NWConnection
    ) {
        var headerText = "HTTP/1.1 \(status)\r\n"
        var merged = headers
        merged["Connection"] = "close"
        if body == nil && merged["Content-Length"] == nil {
            merged["Content-Length"] = "0"
        }
        for (key, value) in merged {
            headerText += "\(key): \(value)\r\n"
        }
        headerText += "\r\n"

        var payload = Data(headerText.utf8)
        if let body {
            payload.append(body)
        }
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Playback State, Commands & Caching

    private func handlePlayerNotification(_ notification: Notification) {
        let info = notification.userInfo
        bridgeQueue.async { [weak self] in
            guard let self else { return }
            let elapsed = Date().timeIntervalSince(self.lastCommandTimestamp)
            let notifState = (info?["Player State"] as? String)?.lowercased()
            self.cacheLock.lock()
            let currentStateStr = self.stateCache?.playbackState.rawValue
            self.cacheLock.unlock()
            if elapsed < 0.15, let notifState, notifState == currentStateStr {
                return
            }

            let snap = self.bridge.fetchFastSnapshot()
            if let newID = snap.trackID,
               let oldID = self.lastKnownTrackID,
               newID != oldID,
               newID != self.lastDequeuedTrackID,
               !self.userQueue.isEmpty {
                let nextUp = self.userQueue.removeFirst()
                self.lastDequeuedTrackID = nextUp.id
                self.lastKnownTrackID = nextUp.id
                self.bridge.playTrack(withID: nextUp.id)
                self.performFastBroadcast(forceAirPlayAndQueue: true)
                return
            }

            self.performFastBroadcast(forceAirPlayAndQueue: true)
        }
    }

    private func instantCachedState() -> MetooPlayerStateData? {
        cacheLock.lock()
        let cached = stateCache
        cacheLock.unlock()

        guard let cached else { return nil }
        let now = Date().timeIntervalSince1970
        let adjustedPos: Double
        if cached.playbackState == .playing, cached.duration > 0 {
            adjustedPos = min(cached.duration, cached.position + max(0, now - cached.timestamp))
        } else {
            adjustedPos = cached.position
        }

        return MetooPlayerStateData(
            playbackState: cached.playbackState,
            volume: cached.volume,
            position: adjustedPos,
            duration: cached.duration,
            timestamp: now,
            track: cached.track,
            currentDevice: cached.currentDevice,
            airPlayDevices: cached.airPlayDevices,
            shuffleEnabled: cached.shuffleEnabled,
            repeatMode: cached.repeatMode,
            currentPlaylistName: cached.currentPlaylistName,
            queue: cached.queue
        )
    }

    private func refreshState(forceFullRefresh: Bool = false, completion: ((MetooPlayerStateData) -> Void)? = nil) {
        bridgeQueue.async { [weak self] in
            self?.performFastBroadcast(forceAirPlayAndQueue: forceFullRefresh, completion: completion)
        }
    }

    private func handleCommand(_ command: MetooRemoteCommand, reply: @escaping (MetooServerEnvelope) -> Void) {
        if command.action == "searchLibrary" {
            let query = command.query ?? ""
            if let cachedResults = searchCachedLibrary(query: query, limit: 40) {
                reply(.searchResponse(query: query, results: cachedResults))
                refreshLibraryIndex(force: false)
                return
            }
            refreshLibraryIndex(force: true)
        } else if command.action == "fetchPlaylists" {
            cacheLock.lock()
            let cached = cachedPlaylists
            cacheLock.unlock()
            if !cached.isEmpty {
                reply(.playlistsResponse(cached))
                refreshPlaylistsCache(force: false)
                return
            }
            refreshPlaylistsCache(force: true) { fresh in
                reply(.playlistsResponse(fresh))
            }
            return
        }

        bridgeQueue.async { [weak self] in
            guard let self else { return }
            self.lastCommandTimestamp = Date()

            var refreshDevices = false
            var refreshQueue = false
            var prePlayPauseState: MetooPlaybackState?

            switch command.action {
            case "playpause":
                self.cacheLock.lock()
                prePlayPauseState = self.stateCache?.playbackState
                self.cacheLock.unlock()
                self.bridge.playPause()
            case "next":
                if !self.userQueue.isEmpty {
                    let nextUp = self.userQueue.removeFirst()
                    self.lastDequeuedTrackID = nextUp.id
                    self.lastKnownTrackID = nextUp.id
                    self.bridge.playTrack(withID: nextUp.id)
                } else {
                    self.bridge.nextTrack()
                }
                refreshQueue = true
            case "previous":
                self.bridge.previousTrack()
                refreshQueue = true
            case "setVolume":
                if let val = command.value { self.bridge.setVolume(val) }
            case "seek":
                if let pos = command.position { self.bridge.seek(toPosition: pos) }
            case "toggleShuffle":
                self.bridge.toggleShuffle()
                refreshQueue = true
            case "cycleRepeat":
                self.bridge.cycleRepeat()
            case "toggleFavorite":
                self.bridge.toggleFavorite()
            case "selectAirPlayDevice":
                if let name = command.deviceName {
                    self.bridge.selectAirPlayDevice(named: name)
                    refreshDevices = true
                }
            case "playPlaylist":
                if let plID = command.playlistId {
                    self.userQueue.removeAll()
                    self.bridge.playPlaylist(withID: plID)
                    refreshQueue = true
                }
            case "playTrack":
                if let tid = command.trackId {
                    self.userQueue.removeAll { $0.id == tid }
                    self.lastDequeuedTrackID = tid
                    self.bridge.playTrack(withID: tid)
                    refreshQueue = true
                }
            case "enqueueNext":
                if let tid = command.trackId, let item = self.resolveTrackItem(tid) {
                    self.userQueue.removeAll { $0.id == item.id }
                    self.userQueue.insert(item, at: 0)
                }
            case "enqueueLast":
                if let tid = command.trackId, let item = self.resolveTrackItem(tid) {
                    self.userQueue.removeAll { $0.id == item.id }
                    self.userQueue.append(item)
                }
            case "clearQueue":
                self.userQueue.removeAll()
            case "searchLibrary":
                let q = command.query ?? ""
                let tracks = self.bridge.searchLibraryFallback(query: q, limit: 35)
                for t in tracks { self.trackLookupCache[t.id] = t }
                reply(.searchResponse(query: q, results: tracks))
                return
            default:
                break
            }

            if let oldState = prePlayPauseState {
                for _ in 0..<6 {
                    let check = self.bridge.fetchFastSnapshot()
                    if check.playbackState != oldState.rawValue { break }
                    Thread.sleep(forTimeInterval: 0.025)
                }
            }

            self.performFastBroadcast(forceAirPlayAndQueue: refreshDevices || refreshQueue)
        }
    }

    private func performFastBroadcast(
        forceAirPlayAndQueue: Bool,
        completion: ((MetooPlayerStateData) -> Void)? = nil
    ) {
        let snapshot = bridge.fetchFastSnapshot()
        let trackChanged = (snapshot.trackID != lastKnownTrackID)
        lastKnownTrackID = snapshot.trackID

        if trackChanged {
            artworkLock.lock()
            if cachedArtworkTrackID != snapshot.trackID {
                cachedArtworkTrackID = nil
                cachedArtworkData = nil
            }
            artworkLock.unlock()
        }

        let contextKey = "\(snapshot.trackID ?? "")|\(snapshot.currentPlaylistName ?? "")"
        let needsQueue = forceAirPlayAndQueue || (cachedQueueContextKey != contextKey)
        let needsAirPlay = forceAirPlayAndQueue
            || cachedAirPlayDevices.isEmpty
            || Date().timeIntervalSince(lastAirPlayFetchTime) > 15.0

        let fastState = buildStateData(from: snapshot)
        cacheLock.lock()
        stateCache = fastState
        let needsInitialIndex = snapshot.isRunning && libraryIndex.isEmpty && !isIndexingLibrary
        cacheLock.unlock()

        if needsInitialIndex {
            refreshLibraryIndex(force: true)
            refreshPlaylistsCache(force: true)
        }

        DispatchQueue.main.async {
            self.isMusicRunning = snapshot.isRunning
        }
        broadcast(envelope: .stateUpdate(fastState))
        completion?(fastState)

        if let trackID = snapshot.trackID {
            updateArtworkCacheIfNeeded(for: trackID)
        } else {
            artworkLock.lock()
            cachedArtworkTrackID = nil
            cachedArtworkData = nil
            artworkLock.unlock()
        }

        if snapshot.isRunning && (needsQueue || needsAirPlay) {
            scheduleDeferredMetadataSync(
                trackID: snapshot.trackID,
                contextKey: contextKey,
                fetchDevices: needsAirPlay,
                fetchQueue: needsQueue
            )
        }
    }

    private func scheduleDeferredMetadataSync(
        trackID: String?,
        contextKey: String,
        fetchDevices: Bool,
        fetchQueue: Bool
    ) {
        pendingSlowRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            var updated = false

            if fetchDevices {
                let devices = self.bridge.fetchAirPlayDevices()
                if devices != self.cachedAirPlayDevices {
                    self.cachedAirPlayDevices = devices
                    updated = true
                }
                self.lastAirPlayFetchTime = Date()
            }

            if fetchQueue {
                let queue = self.bridge.fetchQueue(forCurrentTrackID: trackID)
                for item in queue { self.trackLookupCache[item.id] = item }
                self.cachedQueueContextKey = contextKey
                if queue != self.cachedContextQueue {
                    self.cachedContextQueue = queue
                    updated = true
                }
            }

            if updated {
                let latestSnap = self.bridge.fetchFastSnapshot()
                let enriched = self.buildStateData(from: latestSnap)
                self.cacheLock.lock()
                self.stateCache = enriched
                self.cacheLock.unlock()
                self.broadcast(envelope: .stateUpdate(enriched))
            }
        }
        pendingSlowRefreshWork = work
        bridgeQueue.asyncAfter(deadline: .now() + 0.03, execute: work)
    }

    // MARK: - RAM Library & Playlist Indexing

    private func schedulePeriodicCacheRefresh() {
        indexRefreshTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: indexingQueue)
        timer.schedule(deadline: .now() + 300, repeating: 300, leeway: .seconds(15))
        timer.setEventHandler { [weak self] in
            self?.refreshPlaylistsCache(force: false)
            self?.refreshLibraryIndex(force: false)
        }
        timer.resume()
        indexRefreshTimer = timer
    }

    private static func foldSearchText(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    private func refreshPlaylistsCache(force: Bool, completion: (([MetooPlaylistPayload]) -> Void)? = nil) {
        cacheLock.lock()
        let age = Date().timeIntervalSince(lastPlaylistsFetchTime)
        let current = cachedPlaylists
        if (!force && !current.isEmpty && age < 90) || isRefreshingPlaylists {
            cacheLock.unlock()
            completion?(current)
            return
        }
        isRefreshingPlaylists = true
        cacheLock.unlock()

        indexingQueue.async { [weak self] in
            guard let self else { return }
            let fetched = self.indexBridge.fetchPlaylists()
            self.cacheLock.lock()
            if !fetched.isEmpty || self.cachedPlaylists.isEmpty {
                self.cachedPlaylists = fetched
                self.lastPlaylistsFetchTime = Date()
            }
            let result = self.cachedPlaylists
            self.isRefreshingPlaylists = false
            self.cacheLock.unlock()

            DispatchQueue.main.async {
                self.cachedPlaylistsCount = result.count
            }
            completion?(result)
            self.prewarmPlaylistThumbnails(Array(result.prefix(18)))
        }
    }

    private func refreshLibraryIndex(force: Bool) {
        cacheLock.lock()
        let age = Date().timeIntervalSince(lastLibraryIndexTime)
        if (!force && !libraryIndex.isEmpty && age < 240) || isIndexingLibrary {
            cacheLock.unlock()
            return
        }
        isIndexingLibrary = true
        cacheLock.unlock()

        indexingQueue.async { [weak self] in
            guard let self else { return }
            let rawTracks = self.indexBridge.fetchAllLibraryTracks()
            if !rawTracks.isEmpty {
                var seen = Set<String>()
                seen.reserveCapacity(rawTracks.count)
                var indexed: [IndexedTrack] = []
                indexed.reserveCapacity(rawTracks.count)
                var lookup: [String: MetooQueueTrackPayload] = [:]
                lookup.reserveCapacity(rawTracks.count)

                for payload in rawTracks where seen.insert(payload.id).inserted {
                    let fName = Self.foldSearchText(payload.name)
                    let fArtist = Self.foldSearchText(payload.artist)
                    let fAlbum = Self.foldSearchText(payload.album)
                    indexed.append(
                        IndexedTrack(
                            track: payload,
                            foldedName: fName,
                            foldedArtist: fArtist,
                            foldedAlbum: fAlbum,
                            searchBlob: "\(fName) \(fArtist) \(fAlbum)"
                        )
                    )
                    lookup[payload.id] = payload
                }

                self.cacheLock.lock()
                self.libraryIndex = indexed
                self.lastLibraryIndexTime = Date()
                self.isIndexingLibrary = false
                self.cacheLock.unlock()

                DispatchQueue.main.async {
                    self.indexedTracksCount = indexed.count
                }
                self.bridgeQueue.async { [weak self] in
                    guard let self else { return }
                    for (k, v) in lookup { self.trackLookupCache[k] = v }
                }
            } else {
                self.cacheLock.lock()
                self.isIndexingLibrary = false
                self.cacheLock.unlock()
            }
        }
    }

    private func searchCachedLibrary(query: String, limit: Int) -> [MetooQueueTrackPayload]? {
        cacheLock.lock()
        let index = libraryIndex
        cacheLock.unlock()

        guard !index.isEmpty else { return nil }
        let foldedQuery = Self.foldSearchText(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !foldedQuery.isEmpty else { return [] }
        let tokens = foldedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }

        var scored: [(Int, MetooQueueTrackPayload)] = []
        scored.reserveCapacity(min(128, index.count))

        for entry in index {
            var ok = true
            for token in tokens where !entry.searchBlob.contains(token) {
                ok = false
                break
            }
            guard ok else { continue }

            let score: Int
            if entry.foldedName == foldedQuery {
                score = 100
            } else if entry.foldedName.hasPrefix(foldedQuery) {
                score = 85
            } else if entry.foldedName.contains(foldedQuery) {
                score = 70
            } else if entry.foldedArtist.hasPrefix(foldedQuery) {
                score = 60
            } else if entry.foldedArtist.contains(foldedQuery) {
                score = 50
            } else if entry.foldedAlbum.contains(foldedQuery) {
                score = 35
            } else {
                score = 20 + tokens.filter { entry.foldedName.contains($0) }.count * 10
            }
            scored.append((score, entry.track))
        }

        scored.sort { lhs, rhs in
            lhs.0 != rhs.0
                ? lhs.0 > rhs.0
                : lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name) == .orderedAscending
        }
        return Array(scored.prefix(limit).map(\.1))
    }

    // MARK: - Artwork Cache Helpers

    private func currentArtwork(
        requestedTrackID: String?,
        matchingETag clientETag: String?,
        completion: @escaping (ArtworkLookupResult) -> Void
    ) {
        artworkLock.lock()
        let cachedID = cachedArtworkTrackID
        let cachedData = cachedArtworkData
        artworkLock.unlock()

        if let cachedID, (requestedTrackID == nil || requestedTrackID == cachedID) {
            let quotedETag = "\"\(cachedID)\""
            if let clientETag, clientETag == quotedETag || clientETag == cachedID {
                completion(.notModified(etag: quotedETag))
                return
            }
            if let cachedData {
                completion(.found(data: cachedData, etag: quotedETag))
                return
            }
        }

        bridgeQueue.async { [weak self] in
            guard let self, let fetched = self.bridge.currentArtworkJPEGData() else {
                completion(.notFound)
                return
            }
            self.artworkLock.lock()
            self.cachedArtworkTrackID = fetched.trackID
            self.cachedArtworkData = fetched.data
            self.artworkLock.unlock()

            if let requestedTrackID, requestedTrackID != fetched.trackID {
                completion(.notFound)
                return
            }
            let quotedETag = "\"\(fetched.trackID)\""
            if let clientETag, clientETag == quotedETag || clientETag == fetched.trackID {
                completion(.notModified(etag: quotedETag))
                return
            }
            completion(.found(data: fetched.data, etag: quotedETag))
        }
    }

    private func prewarmPlaylistThumbnails(_ playlists: [MetooPlaylistPayload]) {
        guard !playlists.isEmpty else { return }
        indexingQueue.async { [weak self] in
            guard let self else { return }
            for playlist in playlists {
                self.artworkLock.lock()
                let handled = self.cachedPlaylistThumbnails[playlist.id] != nil
                    || self.missingPlaylistThumbnails.contains(playlist.id)
                self.artworkLock.unlock()
                if handled { continue }

                if let data = self.indexBridge.playlistThumbnailJPEGData(forPlaylistID: playlist.id), !data.isEmpty {
                    self.artworkLock.lock()
                    self.cachedPlaylistThumbnails[playlist.id] = data
                    self.artworkLock.unlock()
                } else {
                    self.artworkLock.lock()
                    self.missingPlaylistThumbnails.insert(playlist.id)
                    self.artworkLock.unlock()
                }
            }
        }
    }

    private func playlistThumbnail(
        forPlaylistID playlistID: String,
        matchingETag clientETag: String?,
        completion: @escaping (ArtworkLookupResult) -> Void
    ) {
        let quotedETag = "\"pl2-\(playlistID)\""
        artworkLock.lock()
        let cached = cachedPlaylistThumbnails[playlistID]
        let knownMissing = missingPlaylistThumbnails.contains(playlistID)
        artworkLock.unlock()

        if let cached {
            if let clientETag, clientETag == quotedETag || clientETag == "pl2-\(playlistID)" {
                completion(.notModified(etag: quotedETag))
                return
            }
            completion(.found(data: cached, etag: quotedETag))
            return
        }
        if knownMissing {
            completion(.notFound)
            return
        }

        indexingQueue.async { [weak self] in
            guard let self else {
                completion(.notFound)
                return
            }
            if let data = self.indexBridge.playlistThumbnailJPEGData(forPlaylistID: playlistID), !data.isEmpty {
                self.artworkLock.lock()
                self.cachedPlaylistThumbnails[playlistID] = data
                self.artworkLock.unlock()
                completion(.found(data: data, etag: quotedETag))
            } else {
                self.artworkLock.lock()
                self.missingPlaylistThumbnails.insert(playlistID)
                self.artworkLock.unlock()
                completion(.notFound)
            }
        }
    }

    private func updateArtworkCacheIfNeeded(for trackID: String) {
        artworkLock.lock()
        let needsFetch = (cachedArtworkTrackID != trackID || cachedArtworkData == nil)
        artworkLock.unlock()
        guard needsFetch, let fetched = bridge.currentArtworkJPEGData(), fetched.trackID == trackID else { return }
        artworkLock.lock()
        cachedArtworkTrackID = fetched.trackID
        cachedArtworkData = fetched.data
        artworkLock.unlock()
    }

    private func resolveTrackItem(_ trackID: String) -> MetooQueueTrackPayload? {
        if let cached = trackLookupCache[trackID] {
            return MetooQueueTrackPayload(
                id: cached.id,
                name: cached.name,
                artist: cached.artist,
                album: cached.album,
                duration: cached.duration,
                trackNumber: cached.trackNumber,
                isCurrent: false
            )
        }
        if let info = bridge.trackInfo(forTrackID: trackID) {
            trackLookupCache[info.id] = info
            return info
        }
        return nil
    }

    private func buildStateData(from snapshot: MetooMusicSnapshot) -> MetooPlayerStateData {
        let playback = MetooPlaybackState(rawValue: snapshot.playbackState) ?? .stopped
        let repeatMode = MetooRepeatMode(rawValue: snapshot.repeatMode) ?? .off
        let currentDevice = cachedAirPlayDevices.first(where: { $0.selected })?.name
            ?? cachedAirPlayDevices.first?.name
            ?? "Mac"

        let trackPayload: MetooTrackPayload?
        if let tid = snapshot.trackID, let name = snapshot.trackName, !name.isEmpty {
            let encodedID = tid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "current"
            let artworkURL = MetooAddressHelper.localIPv4Address().map {
                "http://\($0):\(artworkPort)/artwork/current.jpg?id=\(encodedID)"
            }
            trackPayload = MetooTrackPayload(
                id: tid,
                name: name,
                artist: snapshot.trackArtist ?? "",
                album: snapshot.trackAlbum ?? "",
                artworkUrl: artworkURL,
                favorited: snapshot.trackFavorited,
                sampleRate: snapshot.trackSampleRate,
                bitRate: snapshot.trackBitRate
            )
        } else {
            trackPayload = nil
        }

        var combinedQueue: [MetooQueueTrackPayload] = []
        if !userQueue.isEmpty {
            let queuedIDs = Set(userQueue.map(\.id))
            if let current = cachedContextQueue.first(where: { $0.isCurrent }) {
                combinedQueue.append(current)
            }
            combinedQueue.append(contentsOf: userQueue)
            for item in cachedContextQueue where !item.isCurrent && !queuedIDs.contains(item.id) {
                combinedQueue.append(item)
            }
        } else {
            combinedQueue = cachedContextQueue
        }

        return MetooPlayerStateData(
            playbackState: playback,
            volume: snapshot.volume,
            position: snapshot.position,
            duration: snapshot.duration,
            timestamp: Date().timeIntervalSince1970,
            track: trackPayload,
            currentDevice: currentDevice,
            airPlayDevices: cachedAirPlayDevices,
            shuffleEnabled: snapshot.shuffleEnabled,
            repeatMode: repeatMode,
            currentPlaylistName: snapshot.currentPlaylistName,
            queue: combinedQueue
        )
    }
}

private enum MetooAddressHelper {
    static func localIPv4Address() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if name == "en0" { return ip }
                    if address == nil { address = ip }
                }
            }
            ptr = interface.ifa_next
        }
        return address
    }
}
