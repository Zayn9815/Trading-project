import Foundation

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

    public static func isNearRoundPsychologicalLevel(price: Double, atr14: Double) -> Bool {
        guard price.isFinite, price > 0, atr14.isFinite, atr14 > 0 else { return false }
        let threshold = 0.15 * atr14
        let step: Double = (price >= 50.0) ? 0.50 : 0.0050
        let nearest = (price / step).rounded() * step
        return abs(price - nearest) <= threshold
    }
}
