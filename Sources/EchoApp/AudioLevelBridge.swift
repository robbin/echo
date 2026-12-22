import Darwin
import EchoCore
import Foundation
import os

/// One bridge per recording. The two producers never take each other's lock.
final class AudioLevelBridge: Sendable {
    private struct SinkSlot: Sendable {
        var pendingMaxPeak = 0.0
        var pendingMaxMeanSquare = 0.0
        var latestPeak = 0.0
        var latestMeanSquare = 0.0
        var lastUptimeNs: UInt64?
        var sequence: UInt64 = 0
    }

    private struct TapSlot: Sendable {
        var pending: TapReading?
        var sequence: UInt64 = 0
    }

    private let sink = OSAllocatedUnfairLock(initialState: SinkSlot())
    private let tap = OSAllocatedUnfairLock(initialState: TapSlot())

    // Only the renderer owns consumed samples and source selection.
    @MainActor private var latestTap: TapReading?
    @MainActor private var selector = MeterSourceSelector()

    static func nowUptimeNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    /// Never wait for the renderer. Losing a display sample cannot affect recorded PCM.
    func tryWriteSinkFromRealtimeThread(peak: Double, sumSquares: Double, sampleCount: Int, uptimeNs: UInt64) {
        guard sampleCount > 0 else { return }
        let meanSquare = sumSquares / Double(sampleCount)
        sink.withLockIfAvailable { slot in
            slot.pendingMaxPeak = max(slot.pendingMaxPeak, peak)
            slot.pendingMaxMeanSquare = max(slot.pendingMaxMeanSquare, meanSquare)
            slot.latestPeak = peak
            slot.latestMeanSquare = meanSquare
            slot.lastUptimeNs = uptimeNs
            slot.sequence &+= 1
        }
    }

    func writeTap(metrics: PCMShortWindowMetrics, uptimeNs: UInt64) {
        // PCM has already reached the detector and recording buffer. Only a visual sample can be lost.
        tap.withLockIfAvailable { slot in
            let pending = slot.pending?.metrics
            let merged = PCMShortWindowMetrics(
                peakMeterLevel: max(pending?.peakMeterLevel ?? 0, metrics.peakMeterLevel),
                tailMeterLevel: metrics.tailMeterLevel,
                maxWindowRMSLevel: max(pending?.maxWindowRMSLevel ?? 0, metrics.maxWindowRMSLevel),
                activeWindowCount: max(pending?.activeWindowCount ?? 0, metrics.activeWindowCount)
            )
            slot.sequence &+= 1
            slot.pending = TapReading(metrics: merged, uptimeNs: uptimeNs, sequence: slot.sequence)
        }
    }

    @MainActor
    func consumeForFrame(nowNs: UInt64 = AudioLevelBridge.nowUptimeNs()) -> FrameMeterLevels {
        let snapshot = sink.withLock { slot in
            defer {
                slot.pendingMaxPeak = 0
                slot.pendingMaxMeanSquare = 0
            }
            return slot
        }
        let reading = snapshot.lastUptimeNs.map { time in
            SinkReading(peak: max(snapshot.pendingMaxPeak, snapshot.latestPeak),
                        rms: sqrt(max(snapshot.pendingMaxMeanSquare, snapshot.latestMeanSquare)),
                        uptimeNs: time, sequence: snapshot.sequence)
        }
        let pending = tap.withLock { slot in
            defer { slot.pending = nil }
            return slot.pending
        }
        if let pending { latestTap = pending }
        return selector.select(sink: reading, tap: latestTap, nowNs: nowNs)
    }

    @MainActor
    func reset() {
        sink.withLock { $0 = SinkSlot() }
        tap.withLock { $0 = TapSlot() }
        latestTap = nil
        selector = MeterSourceSelector()
    }
}
