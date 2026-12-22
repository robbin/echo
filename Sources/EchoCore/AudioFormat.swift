import Foundation

public enum AudioError: Error, LocalizedError {
    case invalidWAV(String)
    case unsupportedFormat(String)
    case ioFailed(String)
    case corruptedWAV(String)

    public var errorDescription: String? {
        switch self {
        case .ioFailed(let reason): return "录音文件读写失败：\(reason)"
        case .corruptedWAV(let reason): return "音频数据损坏：\(reason)"
        case .invalidWAV(let reason): return "无效 WAV 文件：\(reason)"
        case .unsupportedFormat(let reason): return "不支持的音频格式：\(reason)"
        }
    }
}

package struct PCMShortWindowMetrics: Sendable, Equatable {
    package let peakMeterLevel: Float
    package let tailMeterLevel: Float
    package let maxWindowRMSLevel: Float
    package let activeWindowCount: Int

    package init(peakMeterLevel: Float, tailMeterLevel: Float, maxWindowRMSLevel: Float, activeWindowCount: Int) {
        self.peakMeterLevel = peakMeterLevel
        self.tailMeterLevel = tailMeterLevel
        self.maxWindowRMSLevel = maxWindowRMSLevel
        self.activeWindowCount = activeWindowCount
    }
}

public enum AudioFormat {
    public static let sampleRate: Int = 16_000
    public static let channels: Int = 1
    public static let bitsPerSample: Int = 16
    public static let bytesPerSample: Int = 2
    public static let bytesPerSecond: Int = sampleRate * channels * bytesPerSample // 32,000 B/s

    /// Computes perceptually scaled 0.0...1.0 dBFS loudness level from signed 16-bit little-endian PCM data.
    /// Maps typical speech dynamics (-52 dBFS noise floor ... -12 dBFS loud peak) onto 0...1 with a mild
    /// contrast curve so soft speech is clearly visible while loud peaks remain well differentiated.
    public static func rmsLevel(pcm16Data: Data) -> Float {
        let sampleCount = pcm16Data.count / bytesPerSample
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        pcm16Data.withUnsafeBytes { rawBuffer in
            for i in 0..<sampleCount {
                let value = rawBuffer.loadUnaligned(fromByteOffset: i * bytesPerSample, as: Int16.self)
                let sample = Double(Int16(littleEndian: value)) / 32768.0
                sumSquares += sample * sample
            }
        }
        let rms = sqrt(sumSquares / Double(sampleCount))
        guard rms > 1e-6 else { return 0 }

        let db = 20.0 * log10(rms)
        let minDB = -52.0
        let maxDB = -12.0
        let normalized = max(0.0, min(1.0, (db - minDB) / (maxDB - minDB)))
        return Float(pow(normalized, 1.2))
    }

    /// Peak assistance is for display only. Pass zero peak for speech confirmation.
    package static func meterLevel(rms: Double, peak: Double) -> Float {
        let safeRMS = rms.isFinite ? min(1, max(0, rms)) : 0
        let safePeak = peak.isFinite ? min(1, max(0, peak)) : 0
        let effective = max(safeRMS, safePeak * 0.55)
        guard effective > 1e-6 else { return 0 }

        let db = 20 * log10(effective)
        let minDB = -52.0
        let maxDB = -10.0
        let normalized = min(1, max(0, (db - minDB) / (maxDB - minDB)))
        return Float(pow(normalized, 0.82))
    }

    /// Scan complete PCM16LE samples once, including a final partial window.
    package static func shortWindowMetrics(
        pcm16Data: Data, windowSamples: Int = 320
    ) -> PCMShortWindowMetrics {
        let sampleCount = pcm16Data.count / bytesPerSample
        let windowSize = max(1, windowSamples)
        var peakLevel: Float = 0
        var tailLevel: Float = 0
        var maxRMS: Float = 0
        var activeCount = 0

        pcm16Data.withUnsafeBytes { bytes in
            var start = 0
            while start < sampleCount {
                let count = min(windowSize, sampleCount - start)
                var sumSquares = 0.0
                var peak = 0.0
                for i in start..<(start + count) {
                    let raw = bytes.loadUnaligned(fromByteOffset: i * bytesPerSample, as: Int16.self)
                    let sample = Double(Int16(littleEndian: raw)) / 32768.0
                    sumSquares += sample * sample
                    peak = max(peak, abs(sample))
                }
                let rms = sqrt(sumSquares / Double(count))
                let rmsLevel = meterLevel(rms: rms, peak: 0)
                tailLevel = meterLevel(rms: rms, peak: peak)
                peakLevel = max(peakLevel, tailLevel)
                maxRMS = max(maxRMS, rmsLevel)
                if rmsLevel >= 0.14 { activeCount += 1 }
                start += count
            }
        }
        return PCMShortWindowMetrics(peakMeterLevel: peakLevel, tailMeterLevel: tailLevel,
                                     maxWindowRMSLevel: maxRMS, activeWindowCount: activeCount)
    }

    public static func makeWAVHeader(
        dataByteCount: UInt32,
        sampleRate: UInt32 = 16_000,
        channels: UInt16 = 1,
        bitsPerSample: UInt16 = 16
    ) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let riffChunkSize = UInt32(36) &+ dataByteCount

        var header = Data(capacity: 44)
        header.append(contentsOf: "RIFF".utf8)
        header.append(littleEndian: riffChunkSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1)) // PCM
        header.append(littleEndian: channels)
        header.append(littleEndian: sampleRate)
        header.append(littleEndian: byteRate)
        header.append(littleEndian: blockAlign)
        header.append(littleEndian: bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.append(littleEndian: dataByteCount)
        return header
    }

    /// Reads 16kHz mono PCM16LE data from either a `.wav` file or raw `.pcm` file.
    public static func readPCM16(from url: URL) throws -> Data {
        try readPCM16(from: url, recoverHeader: false)
    }

    /// Only Echo's exact placeholder header is eligible for crash recovery.
    public static func readPCM16AllowingUnfinalizedHeader(from url: URL) throws -> Data {
        try readPCM16(from: url, recoverHeader: true)
    }

    private static func readPCM16(from url: URL, recoverHeader: Bool) throws -> Data {
        let data = try Data(contentsOf: url)
        if url.pathExtension.lowercased() == "pcm" {
            guard data.count.isMultiple(of: bytesPerSample) else {
                throw AudioError.corruptedWAV("PCM 样本不完整")
            }
            return data
        }
        guard data.starts(with: "RIFF".utf8) else { throw AudioError.invalidWAV("缺少 RIFF 头") }
        guard data.count >= 12 else { throw AudioError.corruptedWAV("RIFF 头截断") }
        guard data[8..<12].elementsEqual("WAVE".utf8) else { throw AudioError.invalidWAV("缺少 WAVE 标识") }

        let placeholder = makeWAVHeader(dataByteCount: 0)
        if data.count > placeholder.count, data.starts(with: placeholder) {
            guard recoverHeader, (data.count - placeholder.count).isMultiple(of: bytesPerSample) else {
                throw AudioError.corruptedWAV("文件头未回写或 PCM 样本不完整")
            }
            return data.subdata(in: placeholder.count..<data.count)
        }
        let riffEnd = Int(data.readUInt32LE(at: 4)) + 8
        guard riffEnd >= 12, riffEnd <= data.count else { throw AudioError.corruptedWAV("RIFF 长度异常") }

        var offset = 12
        var foundFmt = false
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0

        while offset < riffEnd {
            guard offset + 8 <= riffEnd else { throw AudioError.corruptedWAV("区块头截断") }
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(data.readUInt32LE(at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = payloadStart + chunkSize
            guard payloadEnd <= riffEnd else { throw AudioError.corruptedWAV("\(chunkID) 区块截断") }

            if chunkID == "fmt " {
                guard payloadEnd - payloadStart >= 16 else {
                    throw AudioError.corruptedWAV("fmt 区块过短")
                }
                audioFormat = data.readUInt16LE(at: payloadStart)
                channels = data.readUInt16LE(at: payloadStart + 2)
                sampleRate = data.readUInt32LE(at: payloadStart + 4)
                bitsPerSample = data.readUInt16LE(at: payloadStart + 14)
                foundFmt = true
            } else if chunkID == "data" {
                guard foundFmt else {
                    throw AudioError.invalidWAV("data 区块出现在 fmt 之前")
                }
                guard audioFormat == 1, channels == 1, sampleRate == 16_000, bitsPerSample == 16 else {
                    throw AudioError.unsupportedFormat(
                        "仅支持 16kHz 单声道 16-bit PCM WAV（当前：format=\(audioFormat), ch=\(channels), rate=\(sampleRate), bits=\(bitsPerSample)）"
                    )
                }
                guard chunkSize.isMultiple(of: bytesPerSample) else {
                    throw AudioError.corruptedWAV("PCM 样本不完整")
                }
                return data.subdata(in: payloadStart..<payloadEnd)
            }

            offset = payloadStart + chunkSize + (chunkSize % 2)
        }

        throw AudioError.invalidWAV("未找到 data 区块")
    }
}

/// Incremental PCM writer. Finalization reports both earlier write errors and close failures.
public final class WAVWriter: Sendable {
    private struct State {
        let handle: FileHandle
        var bytesWritten: UInt64 = 0
        var closed = false
        var writeError: AudioError?
    }

    public let url: URL
    private let state: Locked<State>

    public convenience init(url: URL) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            // Exclusive creation prevents truncating an existing recording or following a symlink.
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                let attributes = try fm.attributesOfItem(atPath: url.path)
                guard attributes[.posixPermissions] as? Int == 0o600 else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try handle.write(contentsOf: AudioFormat.makeWAVHeader(dataByteCount: 0))
            } catch {
                // Only clean up the file we successfully created with O_EXCL.
                try? handle.close()
                try? fm.removeItem(at: url)
                throw error
            }
            self.init(url: url, handle: handle)
        } catch {
            throw AudioError.ioFailed("创建 WAV 失败：\(error.localizedDescription)")
        }
    }

    package init(url: URL, handle: FileHandle) {
        self.url = url
        state = Locked(State(handle: handle))
    }

    public func append(_ pcmChunk: Data) {
        state.withLock { state in
            guard !state.closed, state.writeError == nil, !pcmChunk.isEmpty else { return }
            guard UInt64(pcmChunk.count) <= UInt64(UInt32.max - 36) - state.bytesWritten else {
                state.writeError = .ioFailed("WAV 超过 RIFF 长度上限")
                return
            }
            do {
                try state.handle.write(contentsOf: pcmChunk)
                state.bytesWritten += UInt64(pcmChunk.count)
            } catch {
                state.writeError = .ioFailed("追加 PCM 失败：\(error.localizedDescription)")
            }
        }
    }

    public var durationSeconds: Double {
        state.withLock { state in Double(state.bytesWritten) / Double(AudioFormat.bytesPerSecond) }
    }

    /// Synchronous and idempotent, including rethrowing the first failure on repeated close.
    public func close() throws {
        try state.withLock { state in
            if !state.closed {
                state.closed = true
                do {
                    try state.handle.seek(toOffset: 0)
                    try state.handle.write(contentsOf: AudioFormat.makeWAVHeader(dataByteCount: UInt32(state.bytesWritten)))
                    try state.handle.synchronize()
                } catch {
                    state.writeError = state.writeError ?? .ioFailed("回写或同步 WAV 失败：\(error.localizedDescription)")
                }
                do {
                    try state.handle.close()
                } catch {
                    state.writeError = state.writeError ?? .ioFailed("关闭 WAV 失败：\(error.localizedDescription)")
                }
            }
            if let error = state.writeError { throw error }
        }
    }

    deinit {
        try? close()
    }
}

private extension Data {
    mutating func append(littleEndian value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func append(littleEndian value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        let b0 = UInt16(self[offset])
        let b1 = UInt16(self[offset + 1]) << 8
        return b0 | b1
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let b0 = UInt32(self[offset])
        let b1 = UInt32(self[offset + 1]) << 8
        let b2 = UInt32(self[offset + 2]) << 16
        let b3 = UInt32(self[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}
