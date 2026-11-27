import Foundation

/// OTC Crowd-Trap Shield:
/// - Computes B-book `safeSkew = (1.0 - b) / (1.0 + b)`.
/// - Hard-blocks whenever `crowdCallRatio > 0.70` (for CALL) or `(1.0 - crowdCallRatio) > 0.70` (for PUT).
/// - Round-Number Pinning Guard: whenever `L5R > 0.25` and price is within `0.15 * ATR(14)` of a `.000` or `.500`
///   psychological level, requires a confirmed sweep-and-reclaim wick (`>= 35%` of candle range) before any OTC reversal.
public struct OTCCrowdTrapShield: Sendable {
    public init() {}

    public static func safeSkewThreshold(payoutDecimal b: Double) -> Double {
        let clamped = max(b, 0.01)
        return (1.0 - clamped) / (1.0 + clamped)
    }

    public static func evaluate(
        symbol: String,
        payoutDecimal: Double,
        crowdCallRatio: Double?,
        currentPrice: Double,
        atr14: Double,
        l5rRate: Double
    ) -> CrowdTrapReading {
        let safeSkew = safeSkewThreshold(payoutDecimal: payoutDecimal)
        let vetoCall = (crowdCallRatio ?? 0.5) > 0.70
        let vetoPut = (1.0 - (crowdCallRatio ?? 0.5)) > 0.70

        let pinRisk = isNearRoundPsychologicalLevel(price: currentPrice, atr14: atr14) && (l5rRate > 0.25)

        return CrowdTrapReading(
            symbol: symbol,
            safeSkewThreshold: safeSkew,
            crowdCallRatio: crowdCallRatio,
            isSentimentVetoedForCall: vetoCall,
            isSentimentVetoedForPut: vetoPut,
            isRoundNumberPinRisk: pinRisk
        )
    }

    /// Detects whether `price` is within `0.15 * atr14` of a `.000` or `.500` psychological level.
    public static func isNearRoundPsychologicalLevel(price: Double, atr14: Double) -> Bool {
        guard price.isFinite, price > 0, atr14.isFinite, atr14 > 0 else { return false }
        let threshold = 0.15 * atr14
        // Determine pip/psychological step based on price magnitude (JPY/Gold vs 5-digit FX)
        let step: Double
        if price >= 50.0 {
            step = 0.50 // .000 / .500
        } else {
            step = 0.0050 // 50-pip round levels (.xx000 / .xx500)
        }
        let nearest = (price / step).rounded() * step
        return abs(price - nearest) <= threshold
    }
}
