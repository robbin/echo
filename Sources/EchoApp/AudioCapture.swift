import AVFoundation
import CoreAudio
import EchoCore
import Foundation

enum AudioCaptureError: Error, LocalizedError {
    case permissionDenied
    case invalidInputFormat
    case converterCreationFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得麦克风权限，请在「系统设置 -> 隐私与安全性 -> 麦克风」中允许 Echo。"
        case .invalidInputFormat:
            return "无法读取默认麦克风输入格式。"
        case .converterCreationFailed:
            return "无法初始化 16kHz PCM 音频转换器。"
        }
    }
}

enum AudioCapture {
    private static func defaultInputDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    static func currentInputDeviceName() -> String {
        guard let deviceID = defaultInputDevice() else { return "未知麦克风" }
        var name: CFString = "" as CFString
        var nameSize = UInt32(MemoryLayout<CFString>.size)
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, ptr)
        }
        if nameStatus == noErr {
            let resolved = (name as String).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolved.isEmpty { return resolved }
        }
        return "系统默认麦克风"
    }

    static func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    @MainActor
    static func start(
        levelBridge: AudioLevelBridge,
        onInterruption: @escaping @MainActor () -> Void
    ) throws -> CaptureSession {
        guard defaultInputDevice() != nil else { throw AudioCaptureError.invalidInputFormat }
        let session = CaptureSession(levelBridge: levelBridge, onInterruption: onInterruption)
        return try session.start()
    }
}

/// One successful capture owns this monitor together with its ActiveSession.
/// The timer releases this lock before touching the engine, UI or pipeline.
final class SilenceMonitor: @unchecked Sendable {
    let startedAtUptimeNs: UInt64
    private let lock = NSLock()
    private var policy: SilenceAutoStop

    init(seconds: Int) {
        startedAtUptimeNs = AudioLevelBridge.nowUptimeNs()
        policy = SilenceAutoStop(startedAt: startedAtUptimeNs, silenceAutoStopSeconds: seconds)
    }

    fileprivate func appendPCM(_ pcm: Data, at time: UInt64) {
        lock.withLock { policy.appendPCM(pcm, at: time) }
    }

    func hasCaptureLoss(at time: UInt64) -> Bool {
        lock.withLock { policy.hasCaptureLoss(at: time) }
    }

    func check(at time: UInt64, isHoldingInitiatingKey: Bool) -> SilenceAutoStop.Decision {
        lock.withLock { policy.check(at: time, isHoldingInitiatingKey: isHoldingInitiatingKey) }
    }
}

/// Engine and observer lifetime are main-thread only. The tap shares only the locked converter state.
final class CaptureSession: @unchecked Sendable {
    let chunks: AsyncStream<Data>
    private let levelBridge: AudioLevelBridge
    private let onInterruption: @MainActor () -> Void
    @MainActor private var engine: AVAudioEngine?
    @MainActor private var sinkNode: AVAudioSinkNode?
    @MainActor private var observer: NSObjectProtocol?
    @MainActor private var hasTapInstalled = false

    private let stateLock = NSLock()
    private var silenceMonitor: SilenceMonitor?
    private var stopped = false
    private var conversionFailed = false
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var chunkBuffer = Data()
    private var chunkContinuation: AsyncStream<Data>.Continuation?
    private let chunkTargetBytes = AudioFormat.bytesPerSecond / 10

    fileprivate init(
        levelBridge: AudioLevelBridge,
        onInterruption: @escaping @MainActor () -> Void
    ) {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        chunks = stream
        chunkContinuation = continuation
        self.levelBridge = levelBridge
        self.onInterruption = onInterruption
    }

    @MainActor
    fileprivate func start(allowSink: Bool = true) throws -> CaptureSession {
        do {
            try startEngine(allowSink: allowSink)
            return self
        } catch {
            let retryTapOnly = allowSink && sinkNode != nil
            stop(drainTail: false)
            guard retryTapOnly else { throw error }

            // The failed attempt's stream is finished. Never reuse its converter or callbacks.
            levelBridge.reset()
            let fallback = CaptureSession(levelBridge: levelBridge, onInterruption: onInterruption)
            return try fallback.start(allowSink: false)
        }
    }

    @MainActor
    private func startEngine(allowSink: Bool) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let source = input.outputFormat(forBus: 0)
        guard hardware.sampleRate.isFinite, hardware.sampleRate > 0, hardware.channelCount > 0,
              source.sampleRate.isFinite, source.sampleRate > 0, source.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }
        self.engine = engine
        if allowSink && source.commonFormat == .pcmFormatFloat32 && source.channelCount <= 8 {
            let sink = Self.makeSinkNode(source: source, bridge: levelBridge)
            engine.attach(sink)
            sinkNode = sink
            engine.connect(input, to: sink, format: source)
        }

        // Connecting sets the output bus format. A second explicit format would override it.
        let tapFormat = sinkNode == nil ? source : input.outputFormat(forBus: 0)
        guard tapFormat.sampleRate.isFinite, tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(AudioFormat.sampleRate),
            channels: AVAudioChannelCount(AudioFormat.channels), interleaved: true
        ), let converter = AVAudioConverter(from: tapFormat, to: target) else {
            throw AudioCaptureError.converterCreationFailed
        }

        stateLock.withLock {
            self.converter = converter
            targetFormat = target
        }
        let requestedFormat = sinkNode == nil ? source : nil
        input.installTap(onBus: 0, bufferSize: 1024, format: requestedFormat) { @Sendable [weak self] buffer, _ in
            self?.process(buffer)
        }
        hasTapInstalled = true
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // CoreAudio can post this notification from its own teardown path.
            DispatchQueue.main.async { [weak self] in
                guard let self, let engine = self.engine, !engine.isRunning else { return }
                self.onInterruption()
            }
        }

        engine.prepare()
        try engine.start()
    }

    /// Called only on the instance returned by start(), never on a failed dual-path attempt.
    @MainActor
    func beginSilenceMonitoring(seconds: Int) -> SilenceMonitor {
        stateLock.withLock {
            let monitor = SilenceMonitor(seconds: seconds)
            silenceMonitor = monitor
            return monitor
        }
    }

    /// Detect a disconnected device even if its notification is still queued on the main thread.
    @MainActor
    @discardableResult
    func stop(drainTail: Bool) -> Bool {
        guard let engine else { return true }
        let wasRunning = engine.isRunning
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        // Never wait for CoreAudio while holding a lock needed by its tap.
        if hasTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            hasTapInstalled = false
        }
        engine.stop()
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }

        let complete = stateLock.withLock {
            stopped = true
            silenceMonitor = nil
            if drainTail {
                drainConverterLocked()
                if !chunkBuffer.isEmpty { chunkContinuation?.yield(chunkBuffer) }
            }
            chunkBuffer.removeAll()
            chunkContinuation?.finish()
            chunkContinuation = nil
            return !conversionFailed
        }
        engine.reset()
        self.engine = nil
        stateLock.withLock {
            converter = nil
            targetFormat = nil
        }
        return wasRunning && complete
    }

    private static func makeSinkNode(source: AVAudioFormat, bridge: AudioLevelBridge) -> AVAudioSinkNode {
        let isInterleaved = source.isInterleaved
        let channelCount = Int(source.channelCount)
        return AVAudioSinkNode { @Sendable _, frameCount, inputData in
            guard frameCount > 0 else { return noErr }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            guard buffers.count > 0 else { return noErr }
            let stride = isInterleaved ? max(1, min(8, Int(buffers[0].mNumberChannels))) : 1
            let channels = min(channelCount, isInterleaved ? stride : buffers.count)
            var peak = 0.0
            var bestSum = 0.0
            var bestCount = 0

            // Scan channels separately so unused interface inputs cannot dilute the microphone.
            for channel in 0..<channels {
                let buffer = buffers[isInterleaved ? 0 : channel]
                guard let data = buffer.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let frames = min(Int(frameCount), Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * stride))
                let offset = isInterleaved ? channel : 0
                var sum = 0.0
                var count = 0
                for frame in 0..<frames {
                    let sample = Double(samples[frame * stride + offset])
                    guard sample.isFinite else { continue }
                    peak = max(peak, abs(sample))
                    sum += sample * sample
                    count += 1
                }
                if count > 0 && (bestCount == 0 || sum * Double(bestCount) > bestSum * Double(count)) {
                    bestSum = sum
                    bestCount = count
                }
            }
            if bestCount > 0 {
                bridge.tryWriteSinkFromRealtimeThread(peak: peak, sumSquares: bestSum, sampleCount: bestCount,
                                                      uptimeNs: AudioLevelBridge.nowUptimeNs())
            }
            return noErr
        }
    }

    private func process(_ input: AVAudioPCMBuffer) {
        guard input.frameLength > 0 else { return }
        let pcm: Data? = stateLock.withLock {
            guard !stopped, !conversionFailed, let converter, let targetFormat else { return nil }
            guard input.format == converter.inputFormat else {
                conversionFailedLocked()
                return nil
            }
            let ratio = targetFormat.sampleRate / input.format.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                conversionFailedLocked()
                return nil
            }

            var consumed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                guard !consumed else {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else {
                conversionFailedLocked()
                return nil
            }
            return appendLocked(output)
        }
        if let pcm {
            let metrics = AudioFormat.shortWindowMetrics(pcm16Data: pcm)
            levelBridge.writeTap(metrics: metrics, uptimeNs: AudioLevelBridge.nowUptimeNs())
        }
    }

    private func conversionFailedLocked() {
        conversionFailed = true
        guard !stopped else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine != nil else { return }
            self.onInterruption()
        }
    }

    private func drainConverterLocked() {
        guard let converter, let targetFormat, !conversionFailed else { return }
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 1600) else {
            conversionFailed = true
            return
        }
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                status.pointee = .endOfStream
                return nil
            }
            guard status != .error, error == nil else {
                conversionFailed = true
                return
            }
            // The final call can still carry samples, even when returning endOfStream.
            _ = appendLocked(output)
            if status == .endOfStream || output.frameLength == 0 || conversionFailed { return }
        }
    }

    private func appendLocked(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard buffer.frameLength > 0 else { return nil }
        guard let samples = buffer.int16ChannelData?[0] else {
            conversionFailedLocked()
            return nil
        }
        let pcm = Data(bytes: samples, count: Int(buffer.frameLength) * AudioFormat.bytesPerSample)
        // Stamp and deliver in converter order, before splitting into 100 ms network chunks.
        silenceMonitor?.appendPCM(pcm, at: AudioLevelBridge.nowUptimeNs())
        chunkBuffer.append(pcm)
        while chunkBuffer.count >= chunkTargetBytes {
            chunkContinuation?.yield(chunkBuffer.prefix(chunkTargetBytes))
            chunkBuffer.removeFirst(chunkTargetBytes)
        }
        return pcm
    }
}
