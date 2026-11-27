import Foundation

public struct RawStrategySetup: Sendable, Equatable {
    public let strategyID: StrategyID
    public let direction: TradeDirection
    public let requestedExpiry: ExpiryHorizon
    public let setupQualityScore: Double
    public let hasConfirmedSweepReclaimWick: Bool
    public let notes: String
}

/// Live Market Quantitative Strategy Engine:
/// - `liveMeanReversion1m5m`: Asian/Late-NY, `meanReverting`, `ouHalfLifeBars <= 6.0`, BB(20, 2.0) breach + reclaim, RSI(3) & RSI(14), rejection wick >= 30%
/// - `liveTrendPullback1m5m`: London/NY Overlap, `trending`, `CHOP(14) < 38.2`, Kalman velocity aligned, EMA(9/20) ribbon pullback, Stoch(5,3,3) turn, body >= 50%
/// - `liveStructural30m1h`: Strict 3-bar delayed swing pivots (`High[3] == Highest(High, 7)`), ATR FVG (`> 0.35 * ATR`), ATR Liquidity Sweep (`> 0.25 * ATR` + reclaim), Discount/Premium
public enum LiveStrategyEngine {
    private static let eps = 1e-12

    public static func evaluate(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) -> RawStrategySetup? {
        guard candles.count >= 30 else { return nil }
        guard !regime.isPinRiskBlocked else { return nil }

        switch timeframe {
        case .m1, .m5:
            if regime.regime == .meanReverting {
                return evaluateMeanReversion(candles: candles, timeframe: timeframe, regime: regime, verifiedSlots: verifiedExpirySlots)
            } else if regime.regime == .trending {
                return evaluateTrendPullback(candles: candles, higherTFCandles: higherTFCandles, timeframe: timeframe, regime: regime)
            }
            return nil

        case .m30, .h1:
            return evaluateStructuralSMC(candles: candles, timeframe: timeframe, regime: regime)
        }
    }

    private static func evaluateMeanReversion(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        verifiedSlots: Set<ExpiryHorizon>
    ) -> RawStrategySetup? {
        // Require Asian or Late-NY session + valid OU mean-reversion half-life <= 6.0 bars
        guard regime.session == .asian || regime.session == .lateNY else { return nil }
        guard let halfLife = regime.ouHalfLifeBars, halfLife <= 6.0 else { return nil }

        let closes = ContiguousArray(candles.map(\.close))
        let n = candles.count
        guard let bbPrev = VectorIndicators.bollingerBand(closes: closes, endIndex: n - 2, period: 20, multiplier: 2.0),
              let bbCurr = VectorIndicators.bollingerBand(closes: closes, endIndex: n - 1, period: 20, multiplier: 2.0) else {
            return nil
        }

        let rsi3 = VectorIndicators.rsiSeries(closes: closes, period: 3)
        let rsi14 = VectorIndicators.rsiSeries(closes: closes, period: 14)
        let prev = candles[n - 2]
        let curr = candles[n - 1]
        let range = max(curr.high - curr.low, eps)
        let lowerWick = min(curr.open, curr.close) - curr.low
        let upperWick = curr.high - max(curr.open, curr.close)

        let (_, effectiveHorizon, _) = BinaryExpiryCalculator.resolveHorizonFromOU(
            halfLifeBars: halfLife,
            signalTimeframe: timeframe,
            defaultHorizon: .s300,
            verifiedSlots: verifiedSlots
        )

        // CALL reversal: t-1 breached lower BB, RSI(3) < 10 & RSI(14) < 30; bar t closes back inside, RSI(3) re-crosses > 10, lower wick >= 30%
        if prev.close < bbPrev.lower && rsi3[n - 2] < 10.0 && rsi14[n - 2] < 30.0 &&
            curr.close > bbCurr.lower && rsi3[n - 1] >= 10.0 && (lowerWick / range) >= 0.30 {
            let quality = min(100.0, 72.0 + (30.0 - rsi14[n - 2]) * 0.6 + (lowerWick / range) * 25.0)
            return RawStrategySetup(
                strategyID: .liveMeanReversion1m5m,
                direction: .call,
                requestedExpiry: effectiveHorizon,
                setupQualityScore: quality,
                hasConfirmedSweepReclaimWick: true,
                notes: "Live MR CALL: BB reclaim + RSI3/14 + OU HL \(String(format: "%.1f", halfLife))"
            )
        }

        // PUT reversal
        if prev.close > bbPrev.upper && rsi3[n - 2] > 90.0 && rsi14[n - 2] > 70.0 &&
            curr.close < bbCurr.upper && rsi3[n - 1] <= 90.0 && (upperWick / range) >= 0.30 {
            let quality = min(100.0, 72.0 + (rsi14[n - 2] - 70.0) * 0.6 + (upperWick / range) * 25.0)
            return RawStrategySetup(
                strategyID: .liveMeanReversion1m5m,
                direction: .put,
                requestedExpiry: effectiveHorizon,
                setupQualityScore: quality,
                hasConfirmedSweepReclaimWick: true,
                notes: "Live MR PUT: BB reclaim + RSI3/14 + OU HL \(String(format: "%.1f", halfLife))"
            )
        }

        return nil
    }

    private static func evaluateTrendPullback(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot
    ) -> RawStrategySetup? {
        guard regime.session == .london || regime.session == .londonNYOverlap else { return nil }
        guard regime.chop14 < 38.2 else { return nil }

        let closes = ContiguousArray(candles.map(\.close))
        let ema9 = VectorIndicators.emaSeries(values: closes, period: 9)
        let ema20 = VectorIndicators.emaSeries(values: closes, period: 20)
        let stoch = VectorIndicators.stochasticSeries(candles: candles, kPeriod: 5, kSmooth: 3, dSmooth: 3)

        let n = candles.count
        let curr = candles[n - 1]
        let range = max(curr.high - curr.low, eps)
        let body = abs(curr.close - curr.open)
        guard (body / range) >= 0.50 else { return nil }

        // Optional 30m EMA(8/21) alignment + 3-bar slope when higher TF bars are available
        var htfBias: TradeDirection?
        if let htf = higherTFCandles, htf.count >= 25 {
            let hCloses = ContiguousArray(htf.map(\.close))
            let e8 = VectorIndicators.emaSeries(values: hCloses, period: 8)
            let e21 = VectorIndicators.emaSeries(values: hCloses, period: 21)
            let m = hCloses.count - 1
            if e8[m] > e21[m] && e8[m] > e8[m - 3] {
                htfBias = .call
            } else if e8[m] < e21[m] && e8[m] < e8[m - 3] {
                htfBias = .put
            } else {
                return nil
            }
        }

        // Strict Trend-Continuation Guard: Kalman velocity sign must align (blocks counter-trend)
        if regime.kalmanVelocity > 0 && ema9[n - 1] > ema20[n - 1] && (htfBias == nil || htfBias == .call) {
            let pulledIntoRibbon = curr.low <= ema9[n - 1] && curr.close > ema9[n - 1] && curr.close > curr.open
            let stochTurningUp = stoch[n - 1].k > stoch[n - 2].k && stoch[n - 1].k < 65.0
            if pulledIntoRibbon && stochTurningUp {
                let quality = min(100.0, 76.0 + (38.2 - regime.chop14) * 0.5 + (body / range) * 15.0)
                return RawStrategySetup(
                    strategyID: .liveTrendPullback1m5m,
                    direction: .call,
                    requestedExpiry: .s300,
                    setupQualityScore: quality,
                    hasConfirmedSweepReclaimWick: false,
                    notes: "Live Trend Pullback CALL: EMA9/20 + Kalman+ + Stoch turn"
                )
            }
        }

        if regime.kalmanVelocity < 0 && ema9[n - 1] < ema20[n - 1] && (htfBias == nil || htfBias == .put) {
            let pulledIntoRibbon = curr.high >= ema9[n - 1] && curr.close < ema9[n - 1] && curr.close < curr.open
            let stochTurningDown = stoch[n - 1].k < stoch[n - 2].k && stoch[n - 1].k > 35.0
            if pulledIntoRibbon && stochTurningDown {
                let quality = min(100.0, 76.0 + (38.2 - regime.chop14) * 0.5 + (body / range) * 15.0)
                return RawStrategySetup(
                    strategyID: .liveTrendPullback1m5m,
                    direction: .put,
                    requestedExpiry: .s300,
                    setupQualityScore: quality,
                    hasConfirmedSweepReclaimWick: false,
                    notes: "Live Trend Pullback PUT: EMA9/20 + Kalman- + Stoch turn"
                )
            }
        }

        return nil
    }

    /// Strict 3-bar delayed Structural SMC engine (Live 30m/1h ONLY, zero lookahead).
    /// Swing pivot at index `p = i - 3` is readable ONLY after bar `i` closes (`High[p] == Highest(High, p-3...p+3)`).
    public static func evaluateStructuralSMC(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        regime: RegimeSnapshot
    ) -> RawStrategySetup? {
        guard candles.count >= 25 else { return nil }
        let atr = VectorIndicators.atrSeries(candles: candles, period: 14)
        let n = candles.count
        let curr = candles[n - 1]
        let currATR = max(atr[n - 1], eps)

        // Identify strictly causal 3-bar delayed swing highs & swing lows (only indices <= n - 4)
        var lastSwingHigh: Double?
        var lastSwingLow: Double?
        for p in 3...(n - 4) {
            let window = candles[(p - 3)...(p + 3)]
            let maxH = window.map(\.high).max() ?? candles[p].high
            let minL = window.map(\.low).min() ?? candles[p].low
            if candles[p].high >= maxH { lastSwingHigh = candles[p].high }
            if candles[p].low <= minL { lastSwingLow = candles[p].low }
        }

        guard let swingH = lastSwingHigh, let swingL = lastSwingLow, swingH > swingL else { return nil }
        let midPoint = 0.5 * (swingH + swingL)
        let expiry: ExpiryHorizon = (timeframe == .h1) ? .s3600 : .s1800

        // Check unmitigated ATR FVG on (n-3, n-2, n-1) and ATR Liquidity Sweep on curr
        let c0 = candles[n - 3]
        let c2 = candles[n - 1]
        let bullFVG = (c2.low - c0.high) > (0.35 * currATR)
        let bearFVG = (c0.low - c2.high) > (0.35 * currATR)

        let lowerWick = min(curr.open, curr.close) - curr.low
        let upperWick = curr.high - max(curr.open, curr.close)
        let bullSweep = (curr.low < swingL) && (curr.close > swingL) && (lowerWick > 0.25 * currATR)
        let bearSweep = (curr.high > swingH) && (curr.close < swingH) && (upperWick > 0.25 * currATR)

        // Discount zone CALL (with bullish FVG or sweep + reclaim)
        if curr.close <= midPoint && (bullFVG || bullSweep) && curr.close > curr.open {
            // In trending regime, block counter-trend against Kalman velocity
            if regime.regime == .trending && regime.kalmanVelocity < 0 { return nil }
            let quality = 75.0 + (bullFVG ? 10.0 : 0.0) + (bullSweep ? 12.0 : 0.0)
            return RawStrategySetup(
                strategyID: .liveStructural30m1h,
                direction: .call,
                requestedExpiry: expiry,
                setupQualityScore: min(100.0, quality),
                hasConfirmedSweepReclaimWick: bullSweep,
                notes: "Live SMC CALL (3-bar delayed pivot, Discount)"
            )
        }

        // Premium zone PUT
        if curr.close >= midPoint && (bearFVG || bearSweep) && curr.close < curr.open {
            if regime.regime == .trending && regime.kalmanVelocity > 0 { return nil }
            let quality = 75.0 + (bearFVG ? 10.0 : 0.0) + (bearSweep ? 12.0 : 0.0)
            return RawStrategySetup(
                strategyID: .liveStructural30m1h,
                direction: .put,
                requestedExpiry: expiry,
                setupQualityScore: min(100.0, quality),
                hasConfirmedSweepReclaimWick: bearSweep,
                notes: "Live SMC PUT (3-bar delayed pivot, Premium)"
            )
        }

        return nil
    }
}
