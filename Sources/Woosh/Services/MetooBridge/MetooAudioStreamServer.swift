// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Woosh (metoo integration)

import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Network

/// On-demand Core Audio Process Tap (macOS 14.2+) -> Hardware AAC-LC (192 kbps ADTS) streamer for Apple Music.
/// Consumes 0% CPU when no iPhone client is listening.
final class MetooAudioStreamServer {
    static let shared = MetooAudioStreamServer()

    var onListenersCountChanged: ((Int) -> Void)?

    private let stateQueue = DispatchQueue(label: "com.woosh.metoo.audio.state", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.woosh.metoo.audio.encode", qos: .userInteractive)

    private var clients: [ObjectIdentifier: NWConnection] = [:]

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var encoder: MetooAACADTSEncoder?
    private var pendingADTSBatch = Data()
    private var pendingADTSFrameCount = 0
    private let framesPerNetworkBatch = 3

    private init() {}

    func attachClient(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateQueue.async { [weak self] in
            guard let self else { return }

            if self.aggregateDeviceID == kAudioObjectUnknown {
                if let errorMessage = self.startTapLocked() {
                    let body = Data(errorMessage.utf8)
                    let resp = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    var payload = Data(resp.utf8)
                    payload.append(body)
                    connection.send(content: payload, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }

            let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/aac\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    connection.cancel()
                    self.removeClient(key: key)
                    return
                }
                self.stateQueue.async {
                    self.clients[key] = connection
                    self.notifyListenersCountLocked()
                    self.monitorClientDisconnect(connection, key: key)
                }
            })
        }
    }

    func stopAll() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            for conn in self.clients.values {
                conn.cancel()
            }
            self.clients.removeAll()
            self.notifyListenersCountLocked()
            self.stopTapLocked()
        }
    }

    private func notifyListenersCountLocked() {
        let count = clients.count
        DispatchQueue.main.async { [weak self] in
            self?.onListenersCountChanged?(count)
        }
    }

    private func monitorClientDisconnect(_ connection: NWConnection, key: ObjectIdentifier) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.removeClient(key: key)
            default:
                break
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                connection.cancel()
                self?.removeClient(key: key)
            }
        }
    }

    private func removeClient(key: ObjectIdentifier) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.clients.removeValue(forKey: key)
            self.notifyListenersCountLocked()
            if self.clients.isEmpty {
                self.stopTapLocked()
            }
        }
    }

    private func startTapLocked() -> String? {
        guard #available(macOS 14.2, *) else {
            return "Requires macOS 14.2 or later"
        }

        let tapDesc: CATapDescription
        if let musicProcessID = findAudioProcessObjectID(bundleID: "com.apple.Music") {
            tapDesc = CATapDescription(stereoMixdownOfProcesses: [musicProcessID])
        } else {
            let selfExcluded = findAudioProcessObjectID(bundleID: Bundle.main.bundleIdentifier ?? "com.woosh.utils").map { [$0] } ?? []
            tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: selfExcluded)
        }

        tapDesc.uuid = UUID()
        tapDesc.muteBehavior = .mutedWhenTapped
        tapDesc.isPrivate = true
        tapDesc.name = "woosh-metoo-music-tap"

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            return "AudioHardwareCreateProcessTap failed (\(tapStatus))"
        }

        var tapASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(newTapID, &formatAddress, 0, nil, &asbdSize, &tapASBD)
        guard fmtStatus == noErr, tapASBD.mSampleRate > 0 else {
            AudioHardwareDestroyProcessTap(newTapID)
            return "Could not read tap format (\(fmtStatus))"
        }

        let aggUID = "com.woosh.metoo.agg.\(UUID().uuidString)"
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "woosh-metoo-audio-tap",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString
                ]
            ]
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTapID)
            return "AudioHardwareCreateAggregateDevice failed (\(aggStatus))"
        }

        guard let newEncoder = MetooAACADTSEncoder(sourceASBD: tapASBD, bitRate: 192_000) else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            return "Failed to initialize AAC encoder"
        }

        self.tapID = newTapID
        self.aggregateDeviceID = newAggID
        self.audioQueue.sync {
            self.encoder = newEncoder
        }

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, newAggID, audioQueue) { [weak self] _, inInputData, _, _, _ in
            guard let self, let enc = self.encoder else { return }
            let packets = enc.encode(audioBufferList: inInputData)
            guard !packets.isEmpty else { return }

            for packet in packets {
                self.pendingADTSBatch.append(packet)
                self.pendingADTSFrameCount += 1
            }

            if self.pendingADTSFrameCount >= self.framesPerNetworkBatch {
                let batch = self.pendingADTSBatch
                self.pendingADTSBatch = Data()
                self.pendingADTSFrameCount = 0
                self.broadcastAudioBatch(batch)
            }
        }

        guard procStatus == noErr, let validProcID = procID else {
            self.stopTapLocked()
            return "AudioDeviceCreateIOProcIDWithBlock failed (\(procStatus))"
        }

        self.ioProcID = validProcID
        let startStatus = AudioDeviceStart(newAggID, validProcID)
        guard startStatus == noErr else {
            self.stopTapLocked()
            return "AudioDeviceStart failed (\(startStatus))"
        }

        return nil
    }

    private func stopTapLocked() {
        guard #available(macOS 14.2, *) else { return }
        let agg = aggregateDeviceID
        let proc = ioProcID
        let tap = tapID

        aggregateDeviceID = kAudioObjectUnknown
        ioProcID = nil
        tapID = kAudioObjectUnknown

        if agg != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(agg, proc)
                AudioDeviceDestroyIOProcID(agg, proc)
            }
            AudioHardwareDestroyAggregateDevice(agg)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }

        audioQueue.async { [weak self] in
            self?.encoder = nil
            self?.pendingADTSBatch.removeAll(keepingCapacity: false)
            self?.pendingADTSFrameCount = 0
        }
    }

    private func broadcastAudioBatch(_ batch: Data) {
        stateQueue.async { [weak self] in
            guard let self, !self.clients.isEmpty else { return }
            for (key, conn) in self.clients {
                guard conn.state == .ready else { continue }
                conn.send(content: batch, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        conn.cancel()
                        self?.removeClient(key: key)
                    }
                })
            }
        }
    }

    private func findAudioProcessObjectID(bundleID: String) -> AudioObjectID? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &processIDs) == noErr else {
            return nil
        }

        var bundleAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        for pid in processIDs {
            var cfBundle: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(pid, &bundleAddr, 0, nil, &size, &cfBundle) == noErr,
               let str = cfBundle?.takeRetainedValue() as String?,
               str == bundleID {
                return pid
            }
        }
        return nil
    }
}

private final class MetooAACADTSEncoder {
    private let sourceFormat: AVAudioFormat
    private let pcm48kFormat: AVAudioFormat
    private let aacFormat: AVAudioFormat
    private let resampler: AVAudioConverter?
    private let aacConverter: AVAudioConverter
    private let frameSize = 1024

    private var leftRing: [Float] = []
    private var rightRing: [Float] = []

    init?(sourceASBD: AudioStreamBasicDescription, bitRate: Int) {
        var mutableASBD = sourceASBD
        guard let srcFmt = AVAudioFormat(streamDescription: &mutableASBD),
              let targetPCM = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            return nil
        }
        self.sourceFormat = srcFmt
        self.pcm48kFormat = targetPCM

        if srcFmt.sampleRate != 48_000 || srcFmt.commonFormat != .pcmFormatFloat32 {
            self.resampler = AVAudioConverter(from: srcFmt, to: targetPCM)
        } else {
            self.resampler = nil
        }

        var aacASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let outFmt = AVAudioFormat(streamDescription: &aacASBD),
              let conv = AVAudioConverter(from: targetPCM, to: outFmt) else {
            return nil
        }
        conv.bitRate = bitRate
        self.aacFormat = outFmt
        self.aacConverter = conv

        leftRing.reserveCapacity(4096)
        rightRing.reserveCapacity(4096)
    }

    func encode(audioBufferList: UnsafePointer<AudioBufferList>) -> [Data] {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        guard let firstBuf = buffers.first, firstBuf.mDataByteSize > 0 else { return [] }

        let bytesPerFrame = max(1, Int(sourceFormat.streamDescription.pointee.mBytesPerFrame))
        let frameCount = Int(firstBuf.mDataByteSize) / bytesPerFrame
        guard frameCount > 0 else { return [] }

        if resampler == nil {
            let channels = Int(sourceFormat.channelCount)
            if sourceFormat.isInterleaved {
                guard let ptr = firstBuf.mData?.assumingMemoryBound(to: Float.self) else { return [] }
                let totalFloats = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
                let frames = min(frameCount, totalFloats / max(1, channels))
                for i in 0..<frames {
                    let l = ptr[i * channels]
                    let r = channels > 1 ? ptr[i * channels + 1] : l
                    leftRing.append(l)
                    rightRing.append(r)
                }
            } else {
                guard let lPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return [] }
                let count = min(frameCount, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
                leftRing.append(contentsOf: UnsafeBufferPointer(start: lPtr, count: count))
                if buffers.count > 1, let rPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                    let rCount = min(frameCount, Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size)
                    rightRing.append(contentsOf: UnsafeBufferPointer(start: rPtr, count: rCount))
                } else {
                    rightRing.append(contentsOf: UnsafeBufferPointer(start: lPtr, count: count))
                }
            }
        } else {
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
                return []
            }
            inputBuffer.frameLength = AVAudioFrameCount(frameCount)

            let dstBuffers = UnsafeMutableAudioBufferListPointer(inputBuffer.mutableAudioBufferList)
            let copyCount = min(buffers.count, dstBuffers.count)
            for i in 0..<copyCount {
                if let src = buffers[i].mData, let dst = dstBuffers[i].mData {
                    let bytes = min(Int(buffers[i].mDataByteSize), Int(dstBuffers[i].mDataByteSize))
                    memcpy(dst, src, bytes)
                }
            }

            let ratio = 48_000.0 / max(1.0, sourceFormat.sampleRate)
            let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio) + 64)
            guard let resampled = AVAudioPCMBuffer(pcmFormat: pcm48kFormat, frameCapacity: outCap),
                  let resampler else {
                return []
            }
            var supplied = false
            var err: NSError?
            let status = resampler.convert(to: resampled, error: &err) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            guard (status == .haveData || status == .inputRanDry),
                  resampled.frameLength > 0,
                  let channelData = resampled.floatChannelData else {
                return []
            }
            let count = Int(resampled.frameLength)
            leftRing.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: count))
            rightRing.append(contentsOf: UnsafeBufferPointer(start: channelData[1], count: count))
        }

        var outputFrames: [Data] = []
        while leftRing.count >= frameSize && rightRing.count >= frameSize {
            guard let chunk = AVAudioPCMBuffer(pcmFormat: pcm48kFormat, frameCapacity: AVAudioFrameCount(frameSize)),
                  let chunkCh = chunk.floatChannelData else {
                break
            }
            chunk.frameLength = AVAudioFrameCount(frameSize)
            leftRing.withUnsafeBufferPointer { chunkCh[0].update(from: $0.baseAddress!, count: frameSize) }
            rightRing.withUnsafeBufferPointer { chunkCh[1].update(from: $0.baseAddress!, count: frameSize) }
            leftRing.removeFirst(frameSize)
            rightRing.removeFirst(frameSize)

            let outBuffer = AVAudioCompressedBuffer(
                format: aacFormat,
                packetCapacity: 1,
                maximumPacketSize: Int(aacConverter.maximumOutputPacketSize)
            )
            var supplied = false
            var convError: NSError?
            let convStatus = aacConverter.convert(to: outBuffer, error: &convError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return chunk
            }

            if (convStatus == .haveData || convStatus == .inputRanDry), outBuffer.byteLength > 0 {
                let aacBytes = Data(bytes: outBuffer.data, count: Int(outBuffer.byteLength))
                outputFrames.append(Self.wrapADTS(aacPacket: aacBytes))
            }
        }

        return outputFrames
    }

    private static func wrapADTS(aacPacket: Data) -> Data {
        let frameLength = 7 + aacPacket.count
        var header = [UInt8](repeating: 0, count: 7)
        header[0] = 0xFF
        header[1] = 0xF1
        header[2] = 0x4C
        header[3] = UInt8(0x80 | ((frameLength >> 11) & 0x03))
        header[4] = UInt8((frameLength >> 3) & 0xFF)
        header[5] = UInt8(((frameLength & 0x07) << 5) | 0x1F)
        header[6] = 0xFC

        var out = Data(capacity: frameLength)
        out.append(contentsOf: header)
        out.append(aacPacket)
        return out
    }
}
