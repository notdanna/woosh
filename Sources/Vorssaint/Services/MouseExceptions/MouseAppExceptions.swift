// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Combine
import CoreGraphics

/// Apps each mouse feature leaves alone (issue #358). Some apps drive
/// themselves with the wheel and the extra buttons, so a glide or a swallowed
/// click lands as a wrong command inside them; while one of those apps is the
/// one being scrolled or clicked, the feature that named it stands down and
/// the events reach the app exactly as the system produced them. Every
/// feature keeps its own list, so leaving an app out of one never changes
/// what the others do there.
///
/// The app is resolved from the window under the pointer, which is where
/// macOS delivers both the wheel and the click, and falls back to the app in
/// front when the pointer is over no window of its own. Resolving asks the
/// window server, so the answer is cached until the pointer leaves that
/// window; with every list empty, which is the normal case, nothing is
/// resolved at all and the taps cost exactly what they always did.
///
/// The lists are written on the main thread; the taps that ask run on the
/// pointer thread (`PointerTapRunLoop`), so everything they read is guarded by
/// `lock` and the AppKit half of resolving is asked on the main thread.
final class MouseAppExceptions: ObservableObject {
    static let shared = MouseAppExceptions()

    /// Guards the lookups, the source ids and the resolved-app cache: written
    /// on the main thread, read from the tap callbacks.
    private let lock = NSLock()

    /// The stored lists, as bundle identifiers per feature.
    @Published private(set) var lists: [MouseExceptionScope: [String]] = [:]

    /// The same lists as sets, for the lookups the taps make. Under `lock`.
    private var lookups: [MouseExceptionScope: Set<String>] = [:]
    /// True while every list is empty, the fast path out of every question.
    private var allEmpty = true

    /// Source process ids are resolved outside the event tap. The scroll taps
    /// only ask these sets, never AppKit or the workspace, for each wheel event.
    private var sourceProcessIDs: [MouseExceptionScope: Set<Int32>] = [:]
    private var trackedSourceScopes: Set<MouseExceptionScope> = []
    private var runningApplicationsObservation: NSKeyValueObservation?

    /// The last resolved answer: the app, the window it came from (nil when
    /// the pointer was over nothing), where the pointer was and when.
    private var cachedBundleID: String?
    private var cachedRegion: CGRect?
    private var cachedPoint: CGPoint = .zero
    private var cachedAt: TimeInterval = -1

    /// Fast PID -> bundle ID and frontmost app cache so `PointerTapRunLoop`
    /// avoids synchronous `DispatchQueue.main.sync` round trips on mouse moves.
    private var pidToBundleID: [pid_t: String] = [:]
    private var frontmostBundleID: String?
    private var bundleIDByURL: [URL: String] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []

    private static let ownProcessID = Int32(getpid())

    private init() {
        reload()
    }

    // MARK: - The lists

    func reload() {
        let defaults = UserDefaults.standard
        for scope in MouseExceptionScope.allCases {
            let raw = defaults.stringArray(forKey: scope.defaultsKey) ?? []
            let sanitized = Defaults.sanitizedBundleIdentifierList(raw)
            if raw != sanitized {
                defaults.set(sanitized, forKey: scope.defaultsKey)
            }
            lists[scope] = sanitized
            lock.withLock { lookups[scope] = Set(sanitized) }
        }
        lock.withLock { allEmpty = lookups.values.allSatisfy(\.isEmpty) }
        invalidateCache()
        refreshSourceTracking()
    }

    func list(_ scope: MouseExceptionScope) -> [String] { lists[scope] ?? [] }

    /// The lists and source ids a tap needs, copied out under the lock.
    private func lookup(_ scope: MouseExceptionScope) -> (exceptions: Set<String>, sources: Set<Int32>) {
        lock.withLock { (lookups[scope] ?? [], sourceProcessIDs[scope] ?? []) }
    }

    /// AppKit answers on the main thread, since the taps that ask no longer
    /// run there.
    private static func onMain<T>(_ work: () -> T) -> T {
        Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
    }

    func add(_ bundleID: String, to scope: MouseExceptionScope) {
        let bundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty, !list(scope).contains(bundleID) else { return }
        UserDefaults.standard.set(list(scope) + [bundleID], forKey: scope.defaultsKey)
        reload()
    }

    func remove(_ bundleID: String, from scope: MouseExceptionScope) {
        guard list(scope).contains(bundleID) else { return }
        UserDefaults.standard.set(list(scope).filter { $0 != bundleID }, forKey: scope.defaultsKey)
        reload()
    }

    // MARK: - The question the taps ask

    /// True when the app under the pointer or the app that posted the event is
    /// on this feature's list. Source ids are used only by the two scroll taps;
    /// hardware wheel events have no app source and keep the original path.
    func excludesPointerTarget(_ scope: MouseExceptionScope,
                               at point: CGPoint,
                               sourceProcessID: Int64 = 0) -> Bool {
        if lock.withLock({ allEmpty }) { return false }
        let (exceptions, sources) = lookup(scope)
        guard !exceptions.isEmpty else { return false }
        if let pid = MouseAppExceptionSupport.sourceProcessID(sourceProcessID),
           sources.contains(pid) {
            return true
        }
        return MouseAppExceptionSupport.isExcepted(pointerBundleID(at: point), exceptions: exceptions)
    }

    /// True when the app under the pointer or the app in front is on this
    /// feature's list. The side buttons and the button shortcuts send their
    /// command to the app in front, while the click they swallow belonged to
    /// the app under the pointer, so an exception on either side means hands
    /// off.
    func excludesActionTarget(_ scope: MouseExceptionScope,
                              at point: CGPoint,
                              sourceProcessID: Int64 = 0) -> Bool {
        if lock.withLock({ allEmpty }) { return false }
        let (exceptions, sources) = lookup(scope)
        guard !exceptions.isEmpty else { return false }
        if let pid = MouseAppExceptionSupport.sourceProcessID(sourceProcessID),
           sources.contains(pid) {
            return true
        }
        if MouseAppExceptionSupport.isExcepted(pointerBundleID(at: point), exceptions: exceptions) {
            return true
        }
        let cachedFrontmost = lock.withLock { frontmostBundleID }
        let frontmost = cachedFrontmost ?? Self.onMain {
            let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if let id { self.lock.withLock { self.frontmostBundleID = id } }
            return id
        }
        return MouseAppExceptionSupport.isExcepted(frontmost, exceptions: exceptions)
    }

    /// Services that intercept wheel events call this with their tap lifecycle.
    /// With every such feature off, unavailable or carrying an empty list, no
    /// workspace observer or source cache remains alive.
    func setSourceTracking(_ active: Bool, for scope: MouseExceptionScope) {
        lock.withLock {
            if active {
                trackedSourceScopes.insert(scope)
            } else {
                trackedSourceScopes.remove(scope)
            }
        }
        refreshSourceTracking()
    }

    private func refreshSourceTracking() {
        let (shouldTrackSources, hasAnyRules) = lock.withLock {
            (trackedSourceScopes.contains { lookups[$0]?.isEmpty == false }, !allEmpty)
        }
        if hasAnyRules {
            installWorkspaceObserversIfNeeded()
        } else {
            removeWorkspaceObservers()
        }
        guard shouldTrackSources else {
            stopSourceTracking()
            return
        }

        if runningApplicationsObservation == nil {
            runningApplicationsObservation = NSWorkspace.shared.observe(
                \.runningApplications, options: [.initial, .new]) { [weak self] workspace, _ in
                    self?.rebuildSourceProcesses(workspace.runningApplications)
            }
        } else {
            rebuildSourceProcesses(NSWorkspace.shared.runningApplications)
        }
    }

    private func installWorkspaceObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let seedApps = Self.onMain {
            (apps: NSWorkspace.shared.runningApplications,
             front: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        }
        var pidMap: [pid_t: String] = [:]
        for app in seedApps.apps {
            if let id = app.bundleIdentifier {
                pidMap[app.processIdentifier] = id
            }
        }
        lock.withLock {
            pidToBundleID = pidMap
            frontmostBundleID = seedApps.front
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                               object: nil, queue: .main) { [weak self] note in
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                else { return }
                let pid = app.processIdentifier
                let bundleID = app.bundleIdentifier
                self.lock.withLock {
                    self.frontmostBundleID = bundleID
                    if let bundleID { self.pidToBundleID[pid] = bundleID }
                }
            },
            center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                               object: nil, queue: .main) { [weak self] note in
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundleID = app.bundleIdentifier else { return }
                let pid = app.processIdentifier
                self.lock.withLock { self.pidToBundleID[pid] = bundleID }
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                               object: nil, queue: .main) { [weak self] note in
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                else { return }
                let pid = app.processIdentifier
                self.lock.withLock { _ = self.pidToBundleID.removeValue(forKey: pid) }
            }
        ]
    }

    private func removeWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { center.removeObserver(observer) }
        workspaceObservers.removeAll()
        lock.withLock {
            pidToBundleID.removeAll(keepingCapacity: false)
            frontmostBundleID = nil
        }
    }

    private func stopSourceTracking() {
        runningApplicationsObservation?.invalidate()
        runningApplicationsObservation = nil
        lock.withLock { sourceProcessIDs.removeAll(keepingCapacity: false) }
    }

    private func rebuildSourceProcesses(_ applications: [NSRunningApplication]) {
        var rebuilt: [MouseExceptionScope: Set<Int32>] = [:]
        var pidMap: [pid_t: String] = [:]
        var cachedURLs = lock.withLock { bundleIDByURL }
        if cachedURLs.count > 512 { cachedURLs.removeAll(keepingCapacity: true) }
        let (scopes, exceptionsByScope) = lock.withLock { (trackedSourceScopes, lookups) }
        for app in applications {
            if let id = app.bundleIdentifier {
                pidMap[app.processIdentifier] = id
            }
            let bundleIDs = sourceBundleIdentifiers(for: app, cache: &cachedURLs)
            guard !bundleIDs.isEmpty else { continue }
            for scope in scopes {
                guard let exceptions = exceptionsByScope[scope],
                      MouseAppExceptionSupport.isExcepted(bundleIDs,
                                                          exceptions: exceptions) else { continue }
                rebuilt[scope, default: []].insert(app.processIdentifier)
            }
        }
        lock.withLock {
            sourceProcessIDs = rebuilt
            bundleIDByURL = cachedURLs
            for (pid, id) in pidMap { pidToBundleID[pid] = id }
        }
    }

    /// Helpers bundled inside a selected app inherit its exception. This uses
    /// only public bundle URLs and runs on launch or preference changes, never
    /// in the wheel callback.
    private func sourceBundleIdentifiers(for app: NSRunningApplication,
                                         cache: inout [URL: String]) -> [String] {
        var identifiers: [String] = []
        if let bundleID = app.bundleIdentifier {
            identifiers.append(bundleID)
        }

        var url = (app.bundleURL ?? app.executableURL)?.standardizedFileURL
        while let candidate = url, candidate.path != "/" {
            if candidate.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                let bundleID: String?
                if let cached = cache[candidate] {
                    bundleID = cached.isEmpty ? nil : cached
                } else {
                    let resolved = Bundle(url: candidate)?.bundleIdentifier
                    cache[candidate] = resolved ?? ""
                    bundleID = resolved
                }
                if let bundleID, !identifiers.contains(bundleID) {
                    identifiers.append(bundleID)
                }
            }
            let parent = candidate.deletingLastPathComponent()
            guard parent != candidate else { break }
            url = parent
        }
        return identifiers
    }

    // MARK: - Resolving

    /// The app that owns the window under the pointer, falling back to the
    /// app in front when the pointer is over none.
    private func pointerBundleID(at point: CGPoint) -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        // The cache answers under the lock; resolving happens outside it,
        // since fallback resolution ends up on the main thread.
        let answer = lock.withLock { () -> (settled: Bool, identity: String?) in
            guard !allEmpty else { return (true, nil) }
            guard MouseAppExceptionSupport.cacheHolds(region: cachedRegion,
                                                      resolvedPoint: cachedPoint,
                                                      resolvedAt: cachedAt,
                                                      point: point,
                                                      now: now) else { return (false, nil) }
            return (true, cachedBundleID)
        }
        if answer.settled { return answer.identity }

        let window = MouseAppExceptionSupport.pointerWindow(in: Self.onScreenWindows(),
                                                            at: point,
                                                            ownProcessID: Self.ownProcessID)
        let bundleID: String?
        if let window {
            if let cached = lock.withLock({ pidToBundleID[window.processID] }) {
                bundleID = cached
            } else {
                let resolved = Self.onMain {
                    NSRunningApplication(processIdentifier: window.processID)?.bundleIdentifier
                }
                if let resolved {
                    lock.withLock { pidToBundleID[window.processID] = resolved }
                }
                bundleID = resolved
            }
        } else {
            let cachedFront = lock.withLock { frontmostBundleID }
            if let cachedFront {
                bundleID = cachedFront
            } else {
                let resolved = Self.onMain { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
                if let resolved {
                    lock.withLock { frontmostBundleID = resolved }
                }
                bundleID = resolved
            }
        }
        lock.withLock {
            cachedBundleID = bundleID
            cachedRegion = window?.frame
            cachedPoint = point
            cachedAt = now
        }
        return bundleID
    }

    private func invalidateCache() {
        lock.withLock {
            cachedBundleID = nil
            cachedRegion = nil
            cachedAt = -1
        }
    }

    /// The on-screen windows, front to back, without the desktop and its
    /// icons: scrolling the empty desktop must fall through to the app in
    /// front rather than answer with the file manager behind everything.
    private static func onScreenWindows() -> [MouseAppExceptionSupport.Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { info in
            guard let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let x = (raw["X"] as? NSNumber)?.doubleValue,
                  let y = (raw["Y"] as? NSNumber)?.doubleValue,
                  let width = (raw["Width"] as? NSNumber)?.doubleValue,
                  let height = (raw["Height"] as? NSNumber)?.doubleValue,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else {
                return nil
            }
            return MouseAppExceptionSupport.Window(
                frame: CGRect(x: x, y: y, width: width, height: height),
                layer: layer,
                alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                processID: pid)
        }
    }
}
