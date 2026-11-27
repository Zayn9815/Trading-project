import Foundation
import Darwin

/// Triple-Anchor Tamper-Resistant Lockout Evaluator (`kern.boottime` + `CLOCK_MONOTONIC` + server timestamp).
/// - Same boot session: verifies elapsed monotonic time (`currentMonotonic - startMonotonic >= durationSec`).
/// - Post-reboot: fails closed offline until server timestamp verifies `nowServerEpoch >= unlockServerEpoch`.
public enum LockoutAnchorEvaluator {
    public static func currentBootTimeSeconds() -> Int64 {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &tv, &size, nil, 0) == 0 {
            return Int64(tv.tv_sec)
        }
        return 0
    }

    public static func createAnchor(
        durationSeconds: Double,
        nowServerEpoch: TimeInterval?,
        reason: RiskLockReason,
        bootTimeSec: Int64 = currentBootTimeSeconds(),
        monotonicSec: Double = ServerClockSync.currentMonotonicSeconds()
    ) -> LockoutAnchor {
        let baseEpoch = nowServerEpoch ?? Date().timeIntervalSince1970
        return LockoutAnchor(
            unlockServerEpoch: baseEpoch + durationSeconds,
            bootTimeSec: bootTimeSec,
            startMonotonicSec: monotonicSec,
            durationSec: durationSeconds,
            reason: reason
        )
    }

    /// Returns `true` if the lockout is STILL active (fail-closed on clock tampering or post-reboot offline).
    public static func isLockoutActive(
        _ anchor: LockoutAnchor,
        nowServerEpoch: TimeInterval?,
        currentBootTimeSec: Int64 = currentBootTimeSeconds(),
        currentMonotonicSec: Double = ServerClockSync.currentMonotonicSeconds()
    ) -> Bool {
        if currentBootTimeSec == anchor.bootTimeSec && anchor.bootTimeSec > 0 {
            let elapsedMonotonic = currentMonotonicSec - anchor.startMonotonicSec
            if elapsedMonotonic < anchor.durationSec {
                return true
            }
            // Monotonic timer satisfied; if server epoch is available, require it to agree too
            if let serverNow = nowServerEpoch {
                return serverNow < anchor.unlockServerEpoch
            }
            return false
        } else {
            // Device rebooted: fail closed offline until server verifies unlockServerEpoch
            guard let serverNow = nowServerEpoch else {
                return true
            }
            return serverNow < anchor.unlockServerEpoch
        }
    }

    public static func remainingSeconds(
        _ anchor: LockoutAnchor,
        nowServerEpoch: TimeInterval?,
        currentBootTimeSec: Int64 = currentBootTimeSeconds(),
        currentMonotonicSec: Double = ServerClockSync.currentMonotonicSeconds()
    ) -> TimeInterval {
        if currentBootTimeSec == anchor.bootTimeSec && anchor.bootTimeSec > 0 {
            let monoRem = max(0.0, anchor.durationSec - (currentMonotonicSec - anchor.startMonotonicSec))
            if let serverNow = nowServerEpoch {
                return max(monoRem, max(0.0, anchor.unlockServerEpoch - serverNow))
            }
            return monoRem
        } else {
            guard let serverNow = nowServerEpoch else { return anchor.durationSec }
            return max(0.0, anchor.unlockServerEpoch - serverNow)
        }
    }
}
