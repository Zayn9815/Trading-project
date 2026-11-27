import Foundation

/// OTC Synthetic Market Strategy Engine (SMC hard-disabled):
/// - `otcExhaustion1m5m`: `meanReverting`, `ouHalfLifeBars <= 6.0`, `ToxicScore < 65`, Crowd-Trap clear,
///   >= 4 consecutive same-color bars with body > 0.25*ATR (or 3-bar climax > 2.2*ATR), BB(20, 2.2) pierce, RSI(7) > 78 / < 22, wick >= 35%.
/// - `otcDriftContinuation1m5m`: `trending`, `CHOP(14) < 38.2`, Kalman velocity aligned, `ToxicScore < 35`, Crowd-Trap clear,
///   expanding EMA(9/20) pullback + engulfing/pin-bar bounce + RSI(14) turning inside 42...58.
public enum OTCStrategyEngine {
    private static let eps = 1e-12

    public static func evaluate(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        toxicReading: ToxicRadarReading,
        crowdTrap: CrowdTrapReading,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) -> RawStrategySetup? {
        // OTC strategies run strictly on 1m/5m (institutional SMC hard-disabled)
        guard timeframe == .m1 || timeframe == .m5 else { return nil }
        guard candles.count >= 30 else { return nil }
        guard !regime.isPinRiskBlocked else { return nil }
        guard toxicReading.score < 65.0 else { return nil }

        let minQuality = toxicReading.band == .caution ? 85.0 : 75.0

        if regime.regime == .meanReverting {
            return evaluateExhaustionFade(
                candles: candles,
                timeframe: timeframe,
                regime: regime,
                crowdTrap: crowdTrap,
                verifiedSlots: verifiedExpirySlots,
                minQuality: minQuality
            )
        } else if regime.regime == .trending {
            return evaluateDriftContinuation(
                candles: candles,
                higherTFCandles: higherTFCandles,
                timeframe: timeframe,
                regime: regime,
                toxicReading: toxicReading,
                crowdTrap: crowdTrap,
                verifiedSlots: verifiedExpirySlots,
                minQuality: minQuality
            )
        }
        return nil
    }

    private static func evaluateExhaustionFade(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        crowdTrap: CrowdTrapReading,
        verifiedSlots: Set<ExpiryHorizon>,
        minQuality: Double
    ) -> RawStrategySetup? {
        guard let halfLife = regime.ouHalfLifeBars, halfLife <= 6.0 else { return nil }

        let closes = ContiguousArray(candles.map(\.close))
        let atr = VectorIndicators.atrSeries(candles: candles, period: 14)
        let rsi7 = VectorIndicators.rsiSeries(closes: closes, period: 7)
        let n = candles.count
        guard let bb = VectorIndicators.bollingerBand(closes: closes, endIndex: n - 1, period: 20, multiplier: 2.2) else {
            return nil
        }

        let curr = candles[n - 1]
        let currATR = max(atr[n - 1], eps)
        let range = max(curr.high - curr.low, eps)
        let upperWick = curr.high - max(curr.open, curr.close)
        let lowerWick = min(curr.open, curr.close) - curr.low

        // Check >= 4 consecutive same-color bars with body > 0.25 * ATR OR 3-bar climax > 2.2 * ATR
        let last4 = Array(candles.suffix(4))
        let last3 = Array(candles.suffix(3))

        let bull4 = last4.allSatisfy { ($0.close - $0.open) > (0.25 * currATR) }
        let bear4 = last4.allSatisfy { ($0.open - $0.close) > (0.25 * currATR) }
        let bullClimax3 = last3.allSatisfy { $0.close > $0.open } && ((last3.last!.close - last3.first!.open) > 2.2 * currATR)
        let bearClimax3 = last3.allSatisfy { $0.close < $0.open } && ((last3.first!.open - last3.last!.close) > 2.2 * currATR)

        let (_, effectiveHorizon, _) = BinaryExpiryCalculator.resolveHorizonFromOU(
            halfLifeBars: halfLife,
            signalTimeframe: timeframe,
            defaultHorizon: timeframe == .m1 ? .s60 : .s300,
            verifiedSlots: verifiedSlots
        )

        // Overbought exhaustion -> PUT fade
        let upperWickRatio = upperWick / range
        if (bull4 || bullClimax3) && curr.high >= bb.upper && rsi7[n - 1] > 78.0 && upperWickRatio >= 0.35 {
            guard !crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: true) else { return nil }
            let quality = min(100.0, 74.0 + (rsi7[n - 1] - 78.0) * 0.8 + upperWickRatio * 20.0)
            guard quality >= minQuality else { return nil }
            return RawStrategySetup(
                strategyID: .otcExhaustion1m5m,
                direction: .put,
                requestedExpiry: effectiveHorizon,
                setupQualityScore: quality,
                hasConfirmedSweepReclaimWick: true,
                notes: "OTC Exhaustion Fade PUT: BB(2.2) + RSI7 \(String(format: "%.1f", rsi7[n - 1]))"
            )
        }

        // Oversold exhaustion -> CALL fade
        let lowerWickRatio = lowerWick / range
        if (bear4 || bearClimax3) && curr.low <= bb.lower && rsi7[n - 1] < 22.0 && lowerWickRatio >= 0.35 {
            guard !crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: true) else { return nil }
            let quality = min(100.0, 74.0 + (22.0 - rsi7[n - 1]) * 0.8 + lowerWickRatio * 20.0)
            guard quality >= minQuality else { return nil }
            return RawStrategySetup(
                strategyID: .otcExhaustion1m5m,
                direction: .call,
                requestedExpiry: effectiveHorizon,
                setupQualityScore: quality,
                hasConfirmedSweepReclaimWick: true,
                notes: "OTC Exhaustion Fade CALL: BB(2.2) + RSI7 \(String(format: "%.1f", rsi7[n - 1]))"
            )
        }

        return nil
    }

    private static func evaluateDriftContinuation(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        toxicReading: ToxicRadarReading,
        crowdTrap: CrowdTrapReading,
        verifiedSlots: Set<ExpiryHorizon>,
        minQuality: Double
    ) -> RawStrategySetup? {
        guard toxicReading.score < 35.0 else { return nil }
        guard regime.chop14 < 38.2 else { return nil }

        // Optional 30m/1h EMA + Linear Regression R^2 > 0.65 drift bias for 5m
        var htfDriftBias: TradeDirection?
        if timeframe == .m5, let htf = higherTFCandles, htf.count >= 20 {
            let hCloses = ContiguousArray(htf.map(\.close))
            let (slope, r2) = VectorIndicators.linearRegressionR2(values: hCloses, period: 20)
            if r2 > 0.65 {
                htfDriftBias = slope >= 0 ? .call : .put
            }
        }

        let closes = ContiguousArray(candles.map(\.close))
        let ema9 = VectorIndicators.emaSeries(values: closes, period: 9)
        let ema20 = VectorIndicators.emaSeries(values: closes, period: 20)
        let rsi14 = VectorIndicators.rsiSeries(closes: closes, period: 14)
        let n = candles.count
        let curr = candles[n - 1]
        let prev = candles[n - 2]

        let spreadNow = abs(ema9[n - 1] - ema20[n - 1])
        let spreadPrev = abs(ema9[n - 2] - ema20[n - 2])
        guard spreadNow >= spreadPrev else { return nil } // expanding EMA ribbon

        let rawDesired: ExpiryHorizon = (timeframe == .m1) ? .s180 : .s600
        let effectiveHorizon = rawDesired.resolved(against: verifiedSlots)

        let rsiNow = rsi14[n - 1]
        let rsiPrev = rsi14[n - 2]
        guard (42.0...58.0).contains(rsiNow) else { return nil }

        let range = max(curr.high - curr.low, eps)
        let lowerWick = min(curr.open, curr.close) - curr.low
        let upperWick = curr.high - max(curr.open, curr.close)

        // Bullish drift continuation
        if regime.kalmanVelocity > 0 && ema9[n - 1] > ema20[n - 1] && (htfDriftBias == nil || htfDriftBias == .call) {
            let pulledBack = curr.low <= ema9[n - 1] && curr.close > ema9[n - 1]
            let bouncePattern = (curr.close > curr.open && curr.close > prev.high) || ((lowerWick / range) >= 0.40)
            if pulledBack && bouncePattern && rsiNow > rsiPrev {
                guard !crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: (lowerWick / range) >= 0.35) else { return nil }
                let quality = min(100.0, 78.0 + (38.2 - regime.chop14) * 0.5)
                guard quality >= minQuality else { return nil }
                return RawStrategySetup(
                    strategyID: .otcDriftContinuation1m5m,
                    direction: .call,
                    requestedExpiry: effectiveHorizon,
                    setupQualityScore: quality,
                    hasConfirmedSweepReclaimWick: (lowerWick / range) >= 0.35,
                    notes: "OTC Drift Continuation CALL: Expanding EMA9/20 + RSI14 turn"
                )
            }
        }

        // Bearish drift continuation
        if regime.kalmanVelocity < 0 && ema9[n - 1] < ema20[n - 1] && (htfDriftBias == nil || htfDriftBias == .put) {
            let pulledBack = curr.high >= ema9[n - 1] && curr.close < ema9[n - 1]
            let bouncePattern = (curr.close < curr.open && curr.close < prev.low) || ((upperWick / range) >= 0.40)
            if pulledBack && bouncePattern && rsiNow < rsiPrev {
                guard !crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: (upperWick / range) >= 0.35) else { return nil }
                let quality = min(100.0, 78.0 + (38.2 - regime.chop14) * 0.5)
                guard quality >= minQuality else { return nil }
                return RawStrategySetup(
                    strategyID: .otcDriftContinuation1m5m,
                    direction: .put,
                    requestedExpiry: effectiveHorizon,
                    setupQualityScore: quality,
                    hasConfirmedSweepReclaimWick: (upperWick / range) >= 0.35,
                    notes: "OTC Drift Continuation PUT: Expanding EMA9/20 + RSI14 turn"
                )
            }
        }

        return nil
    }
}
