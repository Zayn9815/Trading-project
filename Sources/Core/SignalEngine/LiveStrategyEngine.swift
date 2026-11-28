import Foundation

public struct RawStrategySetup: Sendable, Equatable {
    public let strategyID: StrategyID
    public let direction: TradeDirection
    public let requestedExpiry: ExpiryHorizon
    public let setupQualityScore: Double
    public let hasConfirmedSweepReclaimWick: Bool
    public let notes: String
}

public enum LiveStrategyEngine {
    private static let eps = 1e-12

    public static func evaluateAll(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) -> [RawStrategySetup] {
        guard candles.count >= 30, !regime.isPinRiskBlocked else { return [] }
        var setups: [RawStrategySetup] = []
        switch timeframe {
        case .m1, .m5:
            if regime.regime == .meanReverting {
                if let s = evaluateMeanReversion(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots) { setups.append(s) }
                if let s = evaluateSessionVWAPRejection(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots) { setups.append(s) }
            }
            if regime.regime == .trending {
                if let s = evaluateTrendPullback(candles: candles, higherTFCandles: higherTFCandles, timeframe: timeframe, regime: regime) { setups.append(s) }
                if let s = evaluateVolatilitySqueezeBreakout(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots) { setups.append(s) }
            }
            if let s = evaluateLiquiditySweepOrderBlock(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots) { setups.append(s) }
            if let s = evaluateMomentumDivergence(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots) { setups.append(s) }
        case .m30, .h1:
            if let s = evaluateStructuralSMC(candles: candles, timeframe: timeframe, regime: regime) { setups.append(s) }
            if let s = evaluateLiquiditySweepOrderBlock(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots) { setups.append(s) }
        }
        return setups.sorted { $0.setupQualityScore > $1.setupQualityScore }
    }

    public static func evaluate(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) -> RawStrategySetup? {
        evaluateAll(candles: candles, higherTFCandles: higherTFCandles, timeframe: timeframe, regime: regime, verifiedExpirySlots: verifiedExpirySlots).first
    }

    private static func evaluateMeanReversion(candles: [ClosedCandle], timeframe: Timeframe, regime: RegimeSnapshot, verifiedSlots: Set<ExpiryHorizon>) -> RawStrategySetup? {
        guard regime.session == .asian || regime.session == .lateNY, let halfLife = regime.ouHalfLifeBars, halfLife <= 6.0 else { return nil }
        let closes = ContiguousArray(candles.map(\.close)), n = candles.count
        guard let bbPrev = VectorIndicators.bollingerBand(closes: closes, endIndex: n - 2, period: 20, multiplier: 2.0),
              let bbCurr = VectorIndicators.bollingerBand(closes: closes, endIndex: n - 1, period: 20, multiplier: 2.0) else { return nil }
        let rsi3 = VectorIndicators.rsiSeries(closes: closes, period: 3), rsi14 = VectorIndicators.rsiSeries(closes: closes, period: 14)
        let prev = candles[n - 2], curr = candles[n - 1], range = max(curr.high - curr.low, eps)
        let lowerWick = min(curr.open, curr.close) - curr.low, upperWick = curr.high - max(curr.open, curr.close)
        let (_, effectiveHorizon, _) = BinaryExpiryCalculator.resolveHorizonFromOU(halfLifeBars: halfLife, signalTimeframe: timeframe, defaultHorizon: .s300, verifiedSlots: verifiedSlots)

        if prev.close < bbPrev.lower && rsi3[n - 2] < 10.0 && rsi14[n - 2] < 30.0 && curr.close > bbCurr.lower && rsi3[n - 1] >= 10.0 && (lowerWick / range) >= 0.30 {
            return RawStrategySetup(strategyID: .liveMeanReversion1m5m, direction: .call, requestedExpiry: effectiveHorizon, setupQualityScore: min(100.0, 72.0 + (30.0 - rsi14[n - 2]) * 0.6 + (lowerWick / range) * 25.0), hasConfirmedSweepReclaimWick: true, notes: "Live MR CALL")
        }
        if prev.close > bbPrev.upper && rsi3[n - 2] > 90.0 && rsi14[n - 2] > 70.0 && curr.close < bbCurr.upper && rsi3[n - 1] <= 90.0 && (upperWick / range) >= 0.30 {
            return RawStrategySetup(strategyID: .liveMeanReversion1m5m, direction: .put, requestedExpiry: effectiveHorizon, setupQualityScore: min(100.0, 72.0 + (rsi14[n - 2] - 70.0) * 0.6 + (upperWick / range) * 25.0), hasConfirmedSweepReclaimWick: true, notes: "Live MR PUT")
        }
        return nil
    }

    private static func evaluateTrendPullback(candles: [ClosedCandle], higherTFCandles: [ClosedCandle]?, timeframe: Timeframe, regime: RegimeSnapshot) -> RawStrategySetup? {
        guard regime.session == .london || regime.session == .londonNYOverlap, regime.chop14 < 38.2 else { return nil }
        let closes = ContiguousArray(candles.map(\.close))
        let ema9 = VectorIndicators.emaSeries(values: closes, period: 9), ema20 = VectorIndicators.emaSeries(values: closes, period: 20)
        let stoch = VectorIndicators.stochasticSeries(candles: candles, kPeriod: 5, kSmooth: 3, dSmooth: 3)
        let n = candles.count, curr = candles[n - 1], range = max(curr.high - curr.low, eps), body = abs(curr.close - curr.open)
        guard (body / range) >= 0.50 else { return nil }
        var htfBias: TradeDirection?
        if let htf = higherTFCandles, htf.count >= 25 {
            let hc = ContiguousArray(htf.map(\.close)), e8 = VectorIndicators.emaSeries(values: hc, period: 8), e21 = VectorIndicators.emaSeries(values: hc, period: 21), m = hc.count - 1
            if e8[m] > e21[m] && e8[m] > e8[m - 3] { htfBias = .call }
            else if e8[m] < e21[m] && e8[m] < e8[m - 3] { htfBias = .put }
            else { return nil }
        }
        if regime.kalmanVelocity > 0 && ema9[n - 1] > ema20[n - 1] && (htfBias == nil || htfBias == .call) && curr.low <= ema9[n - 1] && curr.close > ema9[n - 1] && curr.close > curr.open && stoch[n - 1].k > stoch[n - 2].k && stoch[n - 1].k < 65.0 {
            return RawStrategySetup(strategyID: .liveTrendPullback1m5m, direction: .call, requestedExpiry: .s300, setupQualityScore: min(100.0, 76.0 + (38.2 - regime.chop14) * 0.5 + (body / range) * 15.0), hasConfirmedSweepReclaimWick: false, notes: "Live Trend Pullback CALL")
        }
        if regime.kalmanVelocity < 0 && ema9[n - 1] < ema20[n - 1] && (htfBias == nil || htfBias == .put) && curr.high >= ema9[n - 1] && curr.close < ema9[n - 1] && curr.close < curr.open && stoch[n - 1].k < stoch[n - 2].k && stoch[n - 1].k > 35.0 {
            return RawStrategySetup(strategyID: .liveTrendPullback1m5m, direction: .put, requestedExpiry: .s300, setupQualityScore: min(100.0, 76.0 + (38.2 - regime.chop14) * 0.5 + (body / range) * 15.0), hasConfirmedSweepReclaimWick: false, notes: "Live Trend Pullback PUT")
        }
        return nil
    }

    public static func evaluateStructuralSMC(candles: [ClosedCandle], timeframe: Timeframe, regime: RegimeSnapshot) -> RawStrategySetup? {
        guard candles.count >= 25 else { return nil }
        let atr = VectorIndicators.atrSeries(candles: candles, period: 14), n = candles.count, curr = candles[n - 1], currATR = max(atr[n - 1], eps)
        var lastSwingHigh: Double?, lastSwingLow: Double?
        for p in 3...(n - 4) {
            let w = candles[(p - 3)...(p + 3)]
            if candles[p].high >= (w.map(\.high).max() ?? candles[p].high) { lastSwingHigh = candles[p].high }
            if candles[p].low <= (w.map(\.low).min() ?? candles[p].low) { lastSwingLow = candles[p].low }
        }
        guard let swingH = lastSwingHigh, let swingL = lastSwingLow, swingH > swingL else { return nil }
        let midPoint = 0.5 * (swingH + swingL), expiry: ExpiryHorizon = (timeframe == .h1) ? .s3600 : .s1800
        let c0 = candles[n - 3], c2 = candles[n - 1]
        let bullFVG = (c2.low - c0.high) > (0.35 * currATR), bearFVG = (c0.low - c2.high) > (0.35 * currATR)
        let lowerWick = min(curr.open, curr.close) - curr.low, upperWick = curr.high - max(curr.open, curr.close)
        let bullSweep = (curr.low < swingL) && (curr.close > swingL) && (lowerWick > 0.25 * currATR)
        let bearSweep = (curr.high > swingH) && (curr.close < swingH) && (upperWick > 0.25 * currATR)

        if curr.close <= midPoint && (bullFVG || bullSweep) && curr.close > curr.open {
            if regime.regime == .trending && regime.kalmanVelocity < 0 { return nil }
            return RawStrategySetup(strategyID: .liveStructural30m1h, direction: .call, requestedExpiry: expiry, setupQualityScore: min(100.0, 75.0 + (bullFVG ? 10.0 : 0.0) + (bullSweep ? 12.0 : 0.0)), hasConfirmedSweepReclaimWick: bullSweep, notes: "Live SMC CALL")
        }
        if curr.close >= midPoint && (bearFVG || bearSweep) && curr.close < curr.open {
            if regime.regime == .trending && regime.kalmanVelocity > 0 { return nil }
            return RawStrategySetup(strategyID: .liveStructural30m1h, direction: .put, requestedExpiry: expiry, setupQualityScore: min(100.0, 75.0 + (bearFVG ? 10.0 : 0.0) + (bearSweep ? 12.0 : 0.0)), hasConfirmedSweepReclaimWick: bearSweep, notes: "Live SMC PUT")
        }
        return nil
    }

    private static func evaluateVolatilitySqueezeBreakout(candles: [ClosedCandle], timeframe: Timeframe, regime: RegimeSnapshot, verifiedSlots: Set<ExpiryHorizon>) -> RawStrategySetup? {
        guard candles.count >= 30, regime.chop14 < 45.0 else { return nil }
        let closes = ContiguousArray(candles.map(\.close)), n = candles.count, curr = candles[n - 1]
        let range = max(curr.high - curr.low, eps), bodyRatio = abs(curr.close - curr.open) / range
        guard bodyRatio >= 0.55 else { return nil }
        let ema20 = VectorIndicators.emaSeries(values: closes, period: 20), atr14 = VectorIndicators.atrSeries(candles: candles, period: 14)
        var squeezeBars = 0
        for offset in 2...5 {
            let idx = n - offset
            if idx >= 19, let bb = VectorIndicators.bollingerBand(closes: closes, endIndex: idx, period: 20, multiplier: 2.0) {
                let kcUp = ema20[idx] + 1.5 * atr14[idx], kcLo = ema20[idx] - 1.5 * atr14[idx]
                if bb.upper < kcUp && bb.lower > kcLo { squeezeBars += 1 }
            }
        }
        guard squeezeBars >= 3, let bbCurr = VectorIndicators.bollingerBand(closes: closes, endIndex: n - 1, period: 20, multiplier: 2.0) else { return nil }
        let horizon = (timeframe == .m1 ? ExpiryHorizon.s180 : .s300).resolved(against: verifiedSlots)
        if curr.close > bbCurr.upper && curr.close > curr.open && regime.kalmanVelocity > 0 {
            return RawStrategySetup(strategyID: .liveVolatilitySqueezeBreakout, direction: .call, requestedExpiry: horizon, setupQualityScore: min(100.0, 78.0 + bodyRatio * 15.0 + Double(squeezeBars) * 1.5), hasConfirmedSweepReclaimWick: false, notes: "Live Squeeze Breakout CALL")
        }
        if curr.close < bbCurr.lower && curr.close < curr.open && regime.kalmanVelocity < 0 {
            return RawStrategySetup(strategyID: .liveVolatilitySqueezeBreakout, direction: .put, requestedExpiry: horizon, setupQualityScore: min(100.0, 78.0 + bodyRatio * 15.0 + Double(squeezeBars) * 1.5), hasConfirmedSweepReclaimWick: false, notes: "Live Squeeze Breakout PUT")
        }
        return nil
    }

    private static func evaluateLiquiditySweepOrderBlock(candles: [ClosedCandle], timeframe: Timeframe, regime: RegimeSnapshot, verifiedSlots: Set<ExpiryHorizon>) -> RawStrategySetup? {
        guard candles.count >= 25 else { return nil }
        let atr = VectorIndicators.atrSeries(candles: candles, period: 14), n = candles.count, curr = candles[n - 1], currATR = max(atr[n - 1], eps)
        let range = max(curr.high - curr.low, eps)
        let lowerWickRatio = max(0.0, min(curr.open, curr.close) - curr.low) / range
        let upperWickRatio = max(0.0, curr.high - max(curr.open, curr.close)) / range
        var swingH: Double?, swingL: Double?
        for p in 3...(n - 4) {
            let w = candles[(p - 3)...(p + 3)]
            if candles[p].high >= (w.map(\.high).max() ?? candles[p].high) { swingH = candles[p].high }
            if candles[p].low <= (w.map(\.low).min() ?? candles[p].low) { swingL = candles[p].low }
        }
        let horizon = (timeframe == .m1 ? ExpiryHorizon.s180 : .s300).resolved(against: verifiedSlots)
        if let lo = swingL, curr.low < (lo - 0.20 * currATR), curr.close > lo, lowerWickRatio >= 0.35 {
            return RawStrategySetup(strategyID: .liveLiquiditySweepOrderBlock, direction: .call, requestedExpiry: horizon, setupQualityScore: min(100.0, 77.0 + lowerWickRatio * 22.0), hasConfirmedSweepReclaimWick: true, notes: "Live Liquidity Sweep OB CALL")
        }
        if let hi = swingH, curr.high > (hi + 0.20 * currATR), curr.close < hi, upperWickRatio >= 0.35 {
            return RawStrategySetup(strategyID: .liveLiquiditySweepOrderBlock, direction: .put, requestedExpiry: horizon, setupQualityScore: min(100.0, 77.0 + upperWickRatio * 22.0), hasConfirmedSweepReclaimWick: true, notes: "Live Liquidity Sweep OB PUT")
        }
        return nil
    }

    private static func evaluateMomentumDivergence(candles: [ClosedCandle], timeframe: Timeframe, regime: RegimeSnapshot, verifiedSlots: Set<ExpiryHorizon>) -> RawStrategySetup? {
        guard candles.count >= 35 else { return nil }
        let closes = ContiguousArray(candles.map(\.close)), rsi = VectorIndicators.rsiSeries(closes: closes, period: 14)
        let n = candles.count, curr = candles[n - 1], prev = candles[n - 6]
        let range = max(curr.high - curr.low, eps)
        let lowerWickRatio = max(0.0, min(curr.open, curr.close) - curr.low) / range
        let upperWickRatio = max(0.0, curr.high - max(curr.open, curr.close)) / range
        let horizon = (timeframe == .m1 ? ExpiryHorizon.s180 : .s300).resolved(against: verifiedSlots)

        if curr.low < prev.low && rsi[n - 1] > rsi[n - 6] + 4.0 && rsi[n - 1] < 38.0 && lowerWickRatio >= 0.30 {
            return RawStrategySetup(strategyID: .liveMomentumDivergence, direction: .call, requestedExpiry: horizon, setupQualityScore: min(100.0, 75.0 + (rsi[n - 1] - rsi[n - 6]) * 0.8), hasConfirmedSweepReclaimWick: true, notes: "Live Bullish RSI Divergence CALL")
        }
        if curr.high > prev.high && rsi[n - 1] < rsi[n - 6] - 4.0 && rsi[n - 1] > 62.0 && upperWickRatio >= 0.30 {
            return RawStrategySetup(strategyID: .liveMomentumDivergence, direction: .put, requestedExpiry: horizon, setupQualityScore: min(100.0, 75.0 + (rsi[n - 6] - rsi[n - 1]) * 0.8), hasConfirmedSweepReclaimWick: true, notes: "Live Bearish RSI Divergence PUT")
        }
        return nil
    }

    private static func evaluateSessionVWAPRejection(candles: [ClosedCandle], timeframe: Timeframe, regime: RegimeSnapshot, verifiedSlots: Set<ExpiryHorizon>) -> RawStrategySetup? {
        guard candles.count >= 25 else { return nil }
        let vwap = AdvancedQuantMath.computeRollingVWAPProxy(candles: candles, window: 20)
        let closes = ContiguousArray(candles.map(\.close)), rsi7 = VectorIndicators.rsiSeries(closes: closes, period: 7)
        let n = candles.count, curr = candles[n - 1], range = max(curr.high - curr.low, eps)
        let lowerWickRatio = max(0.0, min(curr.open, curr.close) - curr.low) / range
        let upperWickRatio = max(0.0, curr.high - max(curr.open, curr.close)) / range
        let horizon = (timeframe == .m1 ? ExpiryHorizon.s120 : .s300).resolved(against: verifiedSlots)

        if curr.low <= vwap.lower2Sigma && curr.close > vwap.lower2Sigma && rsi7[n - 1] > rsi7[n - 2] && lowerWickRatio >= 0.30 {
            return RawStrategySetup(strategyID: .liveSessionVWAPRejection, direction: .call, requestedExpiry: horizon, setupQualityScore: min(100.0, 76.0 + lowerWickRatio * 20.0), hasConfirmedSweepReclaimWick: true, notes: "Live VWAP -2s Rejection CALL")
        }
        if curr.high >= vwap.upper2Sigma && curr.close < vwap.upper2Sigma && rsi7[n - 1] < rsi7[n - 2] && upperWickRatio >= 0.30 {
            return RawStrategySetup(strategyID: .liveSessionVWAPRejection, direction: .put, requestedExpiry: horizon, setupQualityScore: min(100.0, 76.0 + upperWickRatio * 20.0), hasConfirmedSweepReclaimWick: true, notes: "Live VWAP +2s Rejection PUT")
        }
        return nil
    }
}
