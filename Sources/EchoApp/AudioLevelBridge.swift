import Darwin
import EchoCore
import Foundation
import os.lock

/// One bridge per recording. The two producers never take each other's lock.
final class AudioLevelBridge: @unchecked Sendable {
    private struct SinkSlot {
        var pendingMaxPeak = 0.0
        var pendingMaxMeanSquare = 0.0
        var latestPeak = 0.0
        var latestMeanSquare = 0.0
        var lastUptimeNs: UInt64?
        var sequence: UInt64 = 0
    }

    private let sinkLock: UnsafeMutablePointer<os_unfair_lock>
    private var sink = SinkSlot()
    private let tapLock = NSLock()
    private var pendingTap: TapReading?
    private var tapSequence: UInt64 = 0

    @MainActor private var latestTap: TapReading?
    @MainActor private var selector = MeterSourceSelector()

    init() {
        sinkLock = .allocate(capacity: 1)
        sinkLock.initialize(to: os_unfair_lock())
    }

    deinit {
        sinkLock.deinitialize(count: 1)
        sinkLock.deallocate()
    }

    static func nowUptimeNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    /// Never wait for the renderer. Losing a display sample cannot affect recorded PCM.
    func tryWriteSinkFromRealtimeThread(peak: Double, sumSquares: Double, sampleCount: Int, uptimeNs: UInt64) {
        guard sampleCount > 0, os_unfair_lock_trylock(sinkLock) else { return }
        let meanSquare = sumSquares / Double(sampleCount)
        sink.pendingMaxPeak = max(sink.pendingMaxPeak, peak)
        sink.pendingMaxMeanSquare = max(sink.pendingMaxMeanSquare, meanSquare)
        sink.latestPeak = peak
        sink.latestMeanSquare = meanSquare
        sink.lastUptimeNs = uptimeNs
        sink.sequence &+= 1
        os_unfair_lock_unlock(sinkLock)
    }

    func writeTap(metrics: PCMShortWindowMetrics, uptimeNs: UInt64) {
        // PCM has already reached the detector and recording buffer. Only a visual sample can be lost.
        guard tapLock.try() else { return }
        defer { tapLock.unlock() }
        let pending = pendingTap?.metrics
        let merged = PCMShortWindowMetrics(
            peakMeterLevel: max(pending?.peakMeterLevel ?? 0, metrics.peakMeterLevel),
            tailMeterLevel: metrics.tailMeterLevel,
            maxWindowRMSLevel: max(pending?.maxWindowRMSLevel ?? 0, metrics.maxWindowRMSLevel),
            activeWindowCount: max(pending?.activeWindowCount ?? 0, metrics.activeWindowCount)
        )
        tapSequence &+= 1
        pendingTap = TapReading(metrics: merged, uptimeNs: uptimeNs, sequence: tapSequence)
    }

    @MainActor
    func consumeForFrame(nowNs: UInt64 = AudioLevelBridge.nowUptimeNs()) -> FrameMeterLevels {
        os_unfair_lock_lock(sinkLock)
        let snapshot = sink
        sink.pendingMaxPeak = 0
        sink.pendingMaxMeanSquare = 0
        os_unfair_lock_unlock(sinkLock)

        let reading = snapshot.lastUptimeNs.map { time in
            SinkReading(peak: max(snapshot.pendingMaxPeak, snapshot.latestPeak),
                        rms: sqrt(max(snapshot.pendingMaxMeanSquare, snapshot.latestMeanSquare)),
                        uptimeNs: time, sequence: snapshot.sequence)
        }
        let tap = tapLock.withLock {
            defer { pendingTap = nil }
            return pendingTap
        }
        if let tap { latestTap = tap }
        return selector.select(sink: reading, tap: latestTap, nowNs: nowNs)
    }

    @MainActor
    func reset() {
        os_unfair_lock_lock(sinkLock)
        sink = SinkSlot()
        os_unfair_lock_unlock(sinkLock)
        tapLock.withLock {
            pendingTap = nil
            tapSequence = 0
        }
        latestTap = nil
        selector = MeterSourceSelector()
    }
}
