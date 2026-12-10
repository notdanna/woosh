// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh

import Darwin
import Foundation

/// Minimal, zero-dependency POSIX Unix domain socket client for Discord's local IPC pipe.
final class DiscordIPCClient {
    private var fd: Int32 = -1
    private var connectedClientID: String?

    var isConnected: Bool { fd >= 0 }

    func ensureConnected(clientID: String) -> Bool {
        if fd >= 0, connectedClientID == clientID {
            return true
        }
        disconnect()

        let candidates = DiscordMusicPresenceSupport.ipcSocketPaths(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser.path
        )

        for path in candidates {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            guard let socketFD = openUnixSocket(at: path) else { continue }
            fd = socketFD
            guard performHandshake(clientID: clientID) else {
                disconnect()
                continue
            }
            connectedClientID = clientID
            return true
        }
        return false
    }

    @discardableResult
    func sendActivity(_ payload: Data, clientID: String) -> Bool {
        guard ensureConnected(clientID: clientID) else { return false }
        let frame = DiscordMusicPresenceSupport.encodeIPCFrame(opcode: .frame, payload: payload)
        if writeAll(frame), readFrameIgnoringTimeout() {
            return true
        }
        // Reconnect once in case Discord restarted its IPC socket cleanly.
        disconnect()
        guard ensureConnected(clientID: clientID) else { return false }
        if writeAll(frame) {
            _ = readFrameIgnoringTimeout()
            return true
        }
        disconnect()
        return false
    }

    func clearActivity(pid: Int32) {
        guard fd >= 0,
              let payload = DiscordMusicPresenceSupport.buildClearActivityPayload(
                  pid: pid,
                  nonce: UUID().uuidString) else {
            return
        }
        let frame = DiscordMusicPresenceSupport.encodeIPCFrame(opcode: .frame, payload: payload)
        _ = writeAll(frame)
    }

    func disconnect() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        connectedClientID = nil
    }

    deinit {
        disconnect()
    }

    // MARK: - POSIX transport

    private func openUnixSocket(at path: String) -> Int32? {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }

        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 1, tv_usec: 500_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8)
        guard utf8.count < maxLen else {
            Darwin.close(sock)
            return nil
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: Int8.self, capacity: maxLen) { cPtr in
                for (index, byte) in utf8.enumerated() {
                    cPtr[index] = Int8(bitPattern: byte)
                }
                cPtr[utf8.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count + 1)
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sock, sockPtr, addrLen)
            }
        }
        guard res == 0 else {
            Darwin.close(sock)
            return nil
        }
        return sock
    }

    private func performHandshake(clientID: String) -> Bool {
        guard let handshake = DiscordMusicPresenceSupport.buildHandshakePayload(clientID: clientID) else {
            return false
        }
        let frame = DiscordMusicPresenceSupport.encodeIPCFrame(opcode: .handshake, payload: handshake)
        guard writeAll(frame) else { return false }
        return readFrame() != nil
    }

    private func writeAll(_ data: Data) -> Bool {
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private func readFrameIgnoringTimeout() -> Bool {
        guard fd >= 0 else { return false }
        var fds = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&fds, 1, 250)
        if ready > 0 {
            return readFrame() != nil
        }
        return ready == 0
    }

    private func readFrame() -> Data? {
        guard let header = readExact(8),
              let parsed = DiscordMusicPresenceSupport.decodeIPCFrameHeader(header) else {
            return nil
        }
        guard parsed.length <= 262_144 else { return nil }
        if parsed.length == 0 {
            return Data()
        }
        return readExact(Int(parsed.length))
    }

    private func readExact(_ count: Int) -> Data? {
        guard fd >= 0, count > 0 else { return nil }
        var buffer = Data(count: count)
        var received = 0
        let ok = buffer.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            while received < count {
                let n = Darwin.read(fd, base.advanced(by: received), count - received)
                if n == 0 { return false }
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                received += n
            }
            return true
        }
        return ok ? buffer : nil
    }
}
