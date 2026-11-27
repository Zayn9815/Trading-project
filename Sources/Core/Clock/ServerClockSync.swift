import Foundation
import Darwin
import Network

/// Hampel Min-Delay Upper Envelope server clock synchronizer anchored to `CLOCK_MONOTONIC`.
/// Immune to wall-clock adjustments and resilient to asymmetric downlink jitter bursts.
public actor ServerClockSync: ServerClockSyncing {
    private struct RTTSample: Sendable {
        let rtt: Double
        let monotonicSec: Double
    }

    private var offsetSamples: [Double] = []
    private let maxSamples = 60
    private let minConvergenceSamples = 10
    private var smoothedOffset: Double?
    private let ewmaAlpha = 0.08
    private var rttSamples: [RTTSample] = []
    private let rttWindowSec: Double = 600.0
    private var lastEstimatedErrorMs: Double = 500.0
    private var pathMonitor: NWPathMonitor?

    public init() {}

    public static func currentMonotonicSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
    }

    public func startNetworkPathGuard() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            Task { await self.resetForNetworkChange() }
        }
        monitor.start(queue: DispatchQueue(label: "com.kryossignal.clock.nwpath", qos: .utility))
        pathMonitor = monitor
    }

    public func stopNetworkPathGuard() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    public func ingestTick(serverTimestamp: TimeInterval, monotonicArrivalSec: Double) {
        guard serverTimestamp.isFinite, monotonicArrivalSec.isFinite, serverTimestamp > 0 else { return }
        let y = serverTimestamp - monotonicArrivalSec
        offsetSamples.append(y)
        if offsetSamples.count > maxSamples {
            offsetSamples.removeFirst(offsetSamples.count - maxSamples)
        }
        recomputeEnvelope(nowMonotonicSec: monotonicArrivalSec)
    }

    public func ingestPingRTT(_ rttSeconds: Double) {
        guard rttSeconds.isFinite, rttSeconds >= 0, rttSeconds < 10.0 else { return }
        let now = Self.currentMonotonicSeconds()
        rttSamples.append(RTTSample(rtt: rttSeconds, monotonicSec: now))
        rttSamples.removeAll { (now - $0.monotonicSec) > rttWindowSec }
    }

    public func resetForNetworkChange() {
        offsetSamples.removeAll()
        smoothedOffset = nil
        rttSamples.removeAll()
        lastEstimatedErrorMs = 500.0
    }

    public func currentServerTime() -> TimeInterval? {
        guard offsetSamples.count >= minConvergenceSamples, let offset = smoothedOffset else {
            return nil
        }
        let minRTT = bestMinRTT()
        return Self.currentMonotonicSeconds() + offset + (minRTT / 2.0)
    }

    public func serverTime(forMonotonic monotonicSec: Double) -> TimeInterval? {
        guard offsetSamples.count >= minConvergenceSamples, let offset = smoothedOffset else {
            return nil
        }
        return monotonicSec + offset + (bestMinRTT() / 2.0)
    }

    public func syncStatus() -> ClockSyncStatus {
        guard offsetSamples.count >= minConvergenceSamples, let offset = smoothedOffset else {
            return .unsynced(samplesCollected: offsetSamples.count)
        }
        let minRTT = bestMinRTT()
        return .synced(
            offsetSeconds: offset + (minRTT / 2.0),
            minRTTSeconds: minRTT,
            estimatedErrorMs: lastEstimatedErrorMs
        )
    }

    private func bestMinRTT() -> Double {
        rttSamples.map(\.rtt).min() ?? 0.0
    }

    private func recomputeEnvelope(nowMonotonicSec: Double) {
        guard !offsetSamples.isEmpty else { return }
        let m = Self.median(offsetSamples)
        let absDevs = offsetSamples.map { abs($0 - m) }
        let mad = Self.median(absDevs)
        let sigmaMAD = max(1.4826 * mad, 0.005)

        let upperBound = m + 3.0 * sigmaMAD
        let lowerBound = m - 3.5 * sigmaMAD
        let clean = offsetSamples.filter { $0 <= upperBound && $0 >= lowerBound }.sorted()
        guard !clean.isEmpty else { return }

        // P95 upper envelope corresponds to minimum one-way downlink delay
        let idx = min(clean.count - 1, Int(floor(0.95 * Double(clean.count - 1))))
        let p95 = clean[idx]

        // Do not seed the EWMA until enough samples exist; seeding on a single (possibly
        // lag-burst) sample would bias the smoothed offset for dozens of ticks.
        guard offsetSamples.count >= minConvergenceSamples else { return }

        if let prev = smoothedOffset {
            smoothedOffset = ewmaAlpha * p95 + (1.0 - ewmaAlpha) * prev
        } else {
            smoothedOffset = p95
        }

        let spreadSec = max(0.0, (clean.last ?? p95) - (clean.first ?? p95))
        lastEstimatedErrorMs = min(1000.0, max(5.0, (spreadSec * 0.5 + bestMinRTT() * 0.5) * 1000.0))
        rttSamples.removeAll { (nowMonotonicSec - $0.monotonicSec) > rttWindowSec }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let count = sorted.count
        guard count > 0 else { return 0 }
        if count % 2 == 1 {
            return sorted[count / 2]
        }
        return 0.5 * (sorted[count / 2 - 1] + sorted[count / 2])
    }
}
