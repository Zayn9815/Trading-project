import Foundation

public struct BinaryExpiryCalculator: Sendable {
    public init() {}

    public static func desiredBarsForOUHalfLife(_ halfLifeBars: Double) -> Int? {
        guard halfLifeBars.isFinite, halfLifeBars > 0, halfLifeBars <= 6.0 else { return nil }
        if halfLifeBars <= 2.0 {
            return Int(max(1.0, min(2.0, round(halfLifeBars))))
        } else if halfLifeBars <= 4.5 {
            return Int(max(3.0, min(5.0, round(halfLifeBars))))
        } else {
            return 5
        }
    }

    public static func resolveHorizonFromOU(
        halfLifeBars: Double?,
        signalTimeframe: Timeframe,
        defaultHorizon: ExpiryHorizon,
        verifiedSlots: Set<ExpiryHorizon>
    ) -> (requested: ExpiryHorizon, effective: ExpiryHorizon, didFallback: Bool) {
        let requested: ExpiryHorizon
        if let hl = halfLifeBars, let bars = desiredBarsForOUHalfLife(hl) {
            let rawSeconds = bars * signalTimeframe.rawValue
            requested = ExpiryHorizon.allCases.min { lhs, rhs in
                let dL = abs(lhs.rawValue - rawSeconds)
                let dR = abs(rhs.rawValue - rawSeconds)
                if dL == dR { return lhs.rawValue > rhs.rawValue }
                return dL < dR
            } ?? defaultHorizon
        } else {
            requested = defaultHorizon
        }
        let effective = requested.resolved(against: verifiedSlots)
        return (requested, effective, effective != requested)
    }

    public static func validateExpiry(
        nowServerEpoch: TimeInterval,
        requestedHorizon: ExpiryHorizon,
        verifiedSlots: Set<ExpiryHorizon>,
        expiryMode: ExpiryMode = .time,
        uiReportedExpiryEpoch: TimeInterval? = nil
    ) -> ExpiryValidationResult {
        let effective = requestedHorizon.resolved(against: verifiedSlots)
        let didFallback = effective != requestedHorizon
        let dur = Double(effective.rawValue)

        let targetEpoch: TimeInterval
        var isCutoffLocked = false

        if expiryMode == .timer {
            targetEpoch = nowServerEpoch + dur
        } else {
            let currentBucketStart = floor(nowServerEpoch / dur) * dur
            let elapsedInBucket = nowServerEpoch - currentBucketStart
            if effective == .s60 {
                if elapsedInBucket > 30.0 {
                    isCutoffLocked = true
                    targetEpoch = currentBucketStart + (2.0 * dur)
                } else {
                    targetEpoch = currentBucketStart + dur
                }
            } else {
                let remaining = dur - elapsedInBucket
                if remaining < 30.0 {
                    isCutoffLocked = true
                    targetEpoch = currentBucketStart + (2.0 * dur)
                } else {
                    targetEpoch = currentBucketStart + dur
                }
            }
        }

        let uiDrift: Double?
        let isAligned: Bool
        if let uiEpoch = uiReportedExpiryEpoch, uiEpoch > 0 {
            let drift = uiEpoch - targetEpoch
            uiDrift = drift
            isAligned = abs(drift) <= 5.0
        } else {
            uiDrift = nil
            isAligned = true
        }

        return ExpiryValidationResult(
            requestedHorizon: requestedHorizon,
            effectiveHorizon: effective,
            didFallbackToVerifiedSlot: didFallback,
            targetExpiryEpoch: targetEpoch,
            isCutoffLocked: isCutoffLocked,
            uiDriftSeconds: uiDrift,
            isUIAligned: isAligned
        )
    }

    public static func isWithinNextCandle1mEntryWindow(nowServerEpoch: TimeInterval, candleOpenTime: TimeInterval) -> Bool {
        let elapsed = nowServerEpoch - candleOpenTime
        return elapsed >= 0.0 && elapsed <= 3.0
    }

    public static func crossesLiveFXRolloverBlackout(
        entryServerEpoch: TimeInterval,
        expiryServerEpoch: TimeInterval,
        marketKind: MarketKind,
        horizon: ExpiryHorizon
    ) -> Bool {
        guard marketKind == .live, horizon == .s3600 else { return false }
        let secondsPerDay = 86_400.0
        let blackoutStart = 21.0 * 3600.0 + 55.0 * 60.0
        let blackoutEnd = 22.0 * 3600.0 + 10.0 * 60.0

        let entryDayStart = floor(entryServerEpoch / secondsPerDay) * secondsPerDay
        for dayOffset in 0...1 {
            let wStart = entryDayStart + Double(dayOffset) * secondsPerDay + blackoutStart
            let wEnd = entryDayStart + Double(dayOffset) * secondsPerDay + blackoutEnd
            if entryServerEpoch <= wEnd && expiryServerEpoch >= wStart {
                return true
            }
        }
        return false
    }
}
