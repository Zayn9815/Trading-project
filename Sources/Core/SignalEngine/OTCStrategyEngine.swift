import Foundation

public enum OTCStrategyEngine: Sendable {
    private static let eps = 1e-12

    private struct OTCMarketContext: Sendable {
        let candles: [ClosedCandle]
        let higherTFCandles: [ClosedCandle]?
        let timeframe: Timeframe
        let regime: RegimeSnapshot
        let toxicReading: ToxicRadarReading
        let crowdTrap: CrowdTrapReading
        let verifiedSlots: Set<ExpiryHorizon>
        let minQuality: Double
        let closes: ContiguousArray<Double>
        let atr14: ContiguousArray<Double>
        let ema9: ContiguousArray<Double>
        let ema20: ContiguousArray<Double>
        let rsi7: ContiguousArray<Double>
        let rsi14: ContiguousArray<Double>
        let count: Int
        let curr: ClosedCandle
        let prev: ClosedCandle
        let currATR: Double
        let range: Double
        let body: Double
        let upperWick: Double
        let lowerWick: Double
        let bodyRatio: Double
        let upperWickRatio: Double
        let lowerWickRatio: Double
    }

    private struct KeltnerBand: Sendable { let middle: Double; let upper: Double; let lower: Double }
    private struct DonchianChannel: Sendable { let high: Double; let low: Double }

    public static func evaluateAll(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        toxicReading: ToxicRadarReading,
        crowdTrap: CrowdTrapReading,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) -> [RawStrategySetup] {
        guard timeframe == .m1 || timeframe == .m5 else { return [] }
        guard candles.count >= 30 else { return [] }
        guard !regime.isPinRiskBlocked else { return [] }
        guard regime.regime != .chopOrRandomWalk else { return [] }
        guard toxicReading.score < 65.0, !toxicReading.payoutCompressionOverrideActive else { return [] }

        let context = buildContext(candles: candles, higherTFCandles: higherTFCandles, timeframe: timeframe, regime: regime, toxicReading: toxicReading, crowdTrap: crowdTrap, verifiedSlots: verifiedExpirySlots)
        var setups: [RawStrategySetup] = []
        setups.reserveCapacity(5)
        if let s = evaluateExhaustionFade(context) { setups.append(s) }
        if let s = evaluateDriftContinuation(context) { setups.append(s) }
        if let s = evaluateMicrostructureSnapback(context) { setups.append(s) }
        if let s = evaluateVolatilityCompressionBreak(context) { setups.append(s) }
        if let s = evaluateStopHuntReclaim(context) { setups.append(s) }

        return setups.sorted { lhs, rhs in
            if abs(lhs.setupQualityScore - rhs.setupQualityScore) > 1e-9 { return lhs.setupQualityScore > rhs.setupQualityScore }
            return lhs.strategyID.rawValue < rhs.strategyID.rawValue
        }
    }

    public static func evaluate(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        toxicReading: ToxicRadarReading,
        crowdTrap: CrowdTrapReading,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) -> RawStrategySetup? {
        evaluateAll(candles: candles, higherTFCandles: higherTFCandles, timeframe: timeframe, regime: regime, toxicReading: toxicReading, crowdTrap: crowdTrap, verifiedExpirySlots: verifiedExpirySlots).first
    }

    private static func buildContext(
        candles: [ClosedCandle],
        higherTFCandles: [ClosedCandle]?,
        timeframe: Timeframe,
        regime: RegimeSnapshot,
        toxicReading: ToxicRadarReading,
        crowdTrap: CrowdTrapReading,
        verifiedSlots: Set<ExpiryHorizon>
    ) -> OTCMarketContext {
        let closes = ContiguousArray(candles.map(\.close))
        let atr14 = VectorIndicators.atrSeries(candles: candles, period: 14)
        let ema9 = VectorIndicators.emaSeries(values: closes, period: 9)
        let ema20 = VectorIndicators.emaSeries(values: closes, period: 20)
        let rsi7 = VectorIndicators.rsiSeries(closes: closes, period: 7)
        let rsi14 = VectorIndicators.rsiSeries(closes: closes, period: 14)
        let n = candles.count
        let curr = candles[n - 1]
        let prev = candles[n - 2]
        let currATR = max(VectorIndicators.sanitize(atr14[n - 1], fallback: eps), eps)
        let range = max(VectorIndicators.sanitize(curr.high - curr.low, fallback: eps), eps)
        let body = max(0.0, VectorIndicators.sanitize(abs(curr.close - curr.open), fallback: 0.0))
        let upperWick = max(0.0, VectorIndicators.sanitize(curr.high - max(curr.open, curr.close), fallback: 0.0))
        let lowerWick = max(0.0, VectorIndicators.sanitize(min(curr.open, curr.close) - curr.low, fallback: 0.0))
        let minQuality = toxicReading.band == .caution ? 85.0 : 75.0

        return OTCMarketContext(
            candles: candles, higherTFCandles: higherTFCandles, timeframe: timeframe, regime: regime,
            toxicReading: toxicReading, crowdTrap: crowdTrap, verifiedSlots: verifiedSlots, minQuality: minQuality,
            closes: closes, atr14: atr14, ema9: ema9, ema20: ema20, rsi7: rsi7, rsi14: rsi14,
            count: n, curr: curr, prev: prev, currATR: currATR, range: range, body: body,
            upperWick: upperWick, lowerWick: lowerWick,
            bodyRatio: min(max(body / range, 0.0), 1.0),
            upperWickRatio: min(max(upperWick / range, 0.0), 1.0),
            lowerWickRatio: min(max(lowerWick / range, 0.0), 1.0)
        )
    }

    private static func evaluateExhaustionFade(_ ctx: OTCMarketContext) -> RawStrategySetup? {
        guard ctx.regime.regime == .meanReverting else { return nil }
        guard let halfLife = ctx.regime.ouHalfLifeBars, halfLife.isFinite, halfLife > 0.0, halfLife <= 6.0 else { return nil }
        guard ctx.range >= 0.45 * ctx.currATR else { return nil }
        let n = ctx.count
        guard let bb = VectorIndicators.bollingerBand(closes: ctx.closes, endIndex: n - 1, period: 20, multiplier: 2.2) else { return nil }

        let c0 = ctx.candles[n - 4], c1 = ctx.candles[n - 3], c2 = ctx.candles[n - 2], c3 = ctx.curr
        let last4 = [c0, c1, c2, c3], last3 = [c1, c2, c3]
        let bull4 = last4.allSatisfy { ($0.close - $0.open) > (0.25 * ctx.currATR) }
        let bear4 = last4.allSatisfy { ($0.open - $0.close) > (0.25 * ctx.currATR) }
        let bullClimax3 = last3.allSatisfy { $0.close > $0.open } && ((c3.close - c1.open) > (2.2 * ctx.currATR))
        let bearClimax3 = last3.allSatisfy { $0.close < $0.open } && ((c1.open - c3.close) > (2.2 * ctx.currATR))

        let (_, effectiveHorizon, _) = BinaryExpiryCalculator.resolveHorizonFromOU(halfLifeBars: halfLife, signalTimeframe: ctx.timeframe, defaultHorizon: ctx.timeframe == .m1 ? .s60 : .s300, verifiedSlots: ctx.verifiedSlots)
        let rsiNow = ctx.rsi7[n - 1], l5rPenalty = ctx.toxicReading.l5rRate * 12.0, ouBonus = max(0.0, (6.0 - halfLife) * 1.2)

        if (bull4 || bullClimax3) && c3.high >= bb.upper && rsiNow > 78.0 && ctx.upperWickRatio >= 0.35 && ctx.upperWick >= 0.20 * ctx.currATR && ctx.upperWick > ctx.lowerWick * 1.5 {
            guard !ctx.crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: true) else { return nil }
            let quality = min(max(73.0 + (rsiNow - 78.0) * 0.8 + ctx.upperWickRatio * 20.0 + ouBonus - l5rPenalty, 0.0), 100.0)
            guard quality >= ctx.minQuality else { return nil }
            return RawStrategySetup(strategyID: .otcExhaustion1m5m, direction: .put, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: true, notes: "OTC Exhaustion Fade PUT: BB(2.2) + RSI7 \(String(format: "%.1f", rsiNow))")
        }
        if (bear4 || bearClimax3) && c3.low <= bb.lower && rsiNow < 22.0 && ctx.lowerWickRatio >= 0.35 && ctx.lowerWick >= 0.20 * ctx.currATR && ctx.lowerWick > ctx.upperWick * 1.5 {
            guard !ctx.crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: true) else { return nil }
            let quality = min(max(73.0 + (22.0 - rsiNow) * 0.8 + ctx.lowerWickRatio * 20.0 + ouBonus - l5rPenalty, 0.0), 100.0)
            guard quality >= ctx.minQuality else { return nil }
            return RawStrategySetup(strategyID: .otcExhaustion1m5m, direction: .call, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: true, notes: "OTC Exhaustion Fade CALL: BB(2.2) + RSI7 \(String(format: "%.1f", rsiNow))")
        }
        return nil
    }

    private static func evaluateDriftContinuation(_ ctx: OTCMarketContext) -> RawStrategySetup? {
        guard ctx.regime.regime == .trending, ctx.toxicReading.score < 35.0, ctx.regime.chop14 < 38.2, ctx.range >= 0.40 * ctx.currATR, abs(ctx.regime.kalmanInnovationZ) < 2.0 else { return nil }
        let htfDriftBias = computeHTFDriftBias(higherTFCandles: ctx.higherTFCandles)
        let n = ctx.count
        let ema9Now = ctx.ema9[n - 1], ema20Now = ctx.ema20[n - 1], ema20Prev3 = ctx.ema20[n - 4]
        let spreadNow = abs(ema9Now - ema20Now), spreadPrev = abs(ctx.ema9[n - 2] - ctx.ema20[n - 2])
        guard spreadNow >= spreadPrev, spreadNow >= 0.12 * ctx.currATR else { return nil }
        let rsiNow = ctx.rsi14[n - 1], rsiPrev = ctx.rsi14[n - 2]
        guard (42.0...58.0).contains(rsiNow) else { return nil }
        guard let bb20 = VectorIndicators.bollingerBand(closes: ctx.closes, endIndex: n - 1, period: 20, multiplier: 2.0) else { return nil }

        let effectiveHorizon = ((ctx.timeframe == .m1) ? ExpiryHorizon.s180 : .s600).resolved(against: ctx.verifiedSlots)
        let ribbonBonus = min(4.0, (spreadNow / ctx.currATR) * 4.0)

        if ctx.regime.kalmanVelocity > 0.0 && ema9Now > ema20Now && ema20Now >= ema20Prev3 && (htfDriftBias == nil || htfDriftBias == .call) && ctx.curr.close < bb20.upper {
            let pulledBack = ctx.curr.low <= ema9Now && ctx.curr.low >= (ema20Now - 0.50 * ctx.currATR) && ctx.curr.close > ema9Now
            let engulfBounce = ctx.curr.close > ctx.curr.open && ctx.curr.close > ctx.prev.high
            let pinBounce = ctx.lowerWickRatio >= 0.40 && ctx.lowerWick > ctx.upperWick
            if pulledBack && (engulfBounce || pinBounce) && rsiNow > rsiPrev {
                let sweepConfirmed = ctx.lowerWickRatio >= 0.35
                guard !ctx.crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: sweepConfirmed) else { return nil }
                let quality = min(100.0, 76.0 + (38.2 - ctx.regime.chop14) * 0.5 + ribbonBonus + (engulfBounce ? 3.0 : (ctx.lowerWickRatio - 0.40) * 15.0))
                guard quality >= ctx.minQuality else { return nil }
                return RawStrategySetup(strategyID: .otcDriftContinuation1m5m, direction: .call, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: sweepConfirmed, notes: "OTC Drift Continuation CALL")
            }
        }
        if ctx.regime.kalmanVelocity < 0.0 && ema9Now < ema20Now && ema20Now <= ema20Prev3 && (htfDriftBias == nil || htfDriftBias == .put) && ctx.curr.close > bb20.lower {
            let pulledBack = ctx.curr.high >= ema9Now && ctx.curr.high <= (ema20Now + 0.50 * ctx.currATR) && ctx.curr.close < ema9Now
            let engulfBounce = ctx.curr.close < ctx.curr.open && ctx.curr.close < ctx.prev.low
            let pinBounce = ctx.upperWickRatio >= 0.40 && ctx.upperWick > ctx.lowerWick
            if pulledBack && (engulfBounce || pinBounce) && rsiNow < rsiPrev {
                let sweepConfirmed = ctx.upperWickRatio >= 0.35
                guard !ctx.crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: sweepConfirmed) else { return nil }
                let quality = min(100.0, 76.0 + (38.2 - ctx.regime.chop14) * 0.5 + ribbonBonus + (engulfBounce ? 3.0 : (ctx.upperWickRatio - 0.40) * 15.0))
                guard quality >= ctx.minQuality else { return nil }
                return RawStrategySetup(strategyID: .otcDriftContinuation1m5m, direction: .put, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: sweepConfirmed, notes: "OTC Drift Continuation PUT")
            }
        }
        return nil
    }

    private static func evaluateMicrostructureSnapback(_ ctx: OTCMarketContext) -> RawStrategySetup? {
        guard let halfLife = ctx.regime.ouHalfLifeBars, halfLife.isFinite, halfLife > 0.0, halfLife <= 6.5 else { return nil }
        if ctx.regime.regime == .trending && ctx.regime.chop14 < 38.2 { return nil }
        guard ctx.range >= 0.45 * ctx.currATR else { return nil }
        let z = ctx.regime.kalmanInnovationZ
        guard z.isFinite, abs(z) >= 2.3 else { return nil }
        let n = ctx.count
        guard let bb21 = VectorIndicators.bollingerBand(closes: ctx.closes, endIndex: n - 1, period: 20, multiplier: 2.1) else { return nil }
        let bar2Ago = ctx.candles[n - 2], bar3Ago = ctx.candles[n - 3], curr = ctx.curr
        let (_, effectiveHorizon, _) = BinaryExpiryCalculator.resolveHorizonFromOU(halfLifeBars: min(halfLife, 6.0), signalTimeframe: ctx.timeframe, defaultHorizon: ctx.timeframe == .m1 ? .s60 : .s300, verifiedSlots: ctx.verifiedSlots)
        let l5rPenalty = ctx.toxicReading.l5rRate * 10.0, ouBonus = max(0.0, (6.5 - halfLife) * 1.2)

        let upOvershoot2Bar = (curr.high - bar2Ago.open) >= (1.60 * ctx.currATR) && (bar2Ago.close > bar2Ago.open)
        let upOvershoot3Bar = (curr.high - bar3Ago.open) >= (2.00 * ctx.currATR) && (curr.high > bar2Ago.high)
        if z >= 2.3 && (upOvershoot2Bar || upOvershoot3Bar) && curr.high >= bb21.upper && ctx.upperWickRatio >= 0.38 && ctx.upperWick > ctx.lowerWick {
            guard !ctx.crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: true) else { return nil }
            let quality = min(max(75.0 + min(12.0, (z - 2.3) * 6.0) + (ctx.upperWickRatio - 0.38) * 30.0 + ouBonus - l5rPenalty, 0.0), 100.0)
            guard quality >= ctx.minQuality else { return nil }
            return RawStrategySetup(strategyID: .otcMicrostructureSnapback, direction: .put, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: true, notes: "OTC Microstructure Snapback PUT: Kalman z=\(String(format: "%.2f", z))")
        }
        let downOvershoot2Bar = (bar2Ago.open - curr.low) >= (1.60 * ctx.currATR) && (bar2Ago.close < bar2Ago.open)
        let downOvershoot3Bar = (bar3Ago.open - curr.low) >= (2.00 * ctx.currATR) && (curr.low < bar2Ago.low)
        if z <= -2.3 && (downOvershoot2Bar || downOvershoot3Bar) && curr.low <= bb21.lower && ctx.lowerWickRatio >= 0.38 && ctx.lowerWick > ctx.upperWick {
            guard !ctx.crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: true) else { return nil }
            let quality = min(max(75.0 + min(12.0, (abs(z) - 2.3) * 6.0) + (ctx.lowerWickRatio - 0.38) * 30.0 + ouBonus - l5rPenalty, 0.0), 100.0)
            guard quality >= ctx.minQuality else { return nil }
            return RawStrategySetup(strategyID: .otcMicrostructureSnapback, direction: .call, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: true, notes: "OTC Microstructure Snapback CALL: Kalman z=\(String(format: "%.2f", z))")
        }
        return nil
    }

    private static func evaluateVolatilityCompressionBreak(_ ctx: OTCMarketContext) -> RawStrategySetup? {
        guard ctx.toxicReading.score < 35.0, ctx.regime.chop14 < 42.0, ctx.bodyRatio >= 0.55, ctx.range >= 0.60 * ctx.currATR, abs(ctx.regime.kalmanInnovationZ) < 2.8 else { return nil }
        let n = ctx.count
        guard let bbCurr = VectorIndicators.bollingerBand(closes: ctx.closes, endIndex: n - 1, period: 20, multiplier: 2.0),
              let bbPrev = VectorIndicators.bollingerBand(closes: ctx.closes, endIndex: n - 2, period: 20, multiplier: 2.0) else { return nil }
        guard isSqueezeOn(at: n - 2, ctx: ctx) else { return nil }
        var priorSqueezeBars = 1
        for offset in 3...5 where (n - offset) >= 19 && isSqueezeOn(at: n - offset, ctx: ctx) { priorSqueezeBars += 1 }
        guard priorSqueezeBars >= 2 else { return nil }

        let kcCurr = keltnerBand(at: n - 1, ctx: ctx, atrMultiplier: 1.5)
        guard (bbCurr.upper >= kcCurr.upper || bbCurr.lower <= kcCurr.lower) && (bbCurr.stdDev > bbPrev.stdDev) else { return nil }
        let ema9Now = ctx.ema9[n - 1], ema20Now = ctx.ema20[n - 1]
        let spreadNow = abs(ema9Now - ema20Now), spreadPrev = abs(ctx.ema9[n - 2] - ctx.ema20[n - 2])
        guard spreadNow > spreadPrev, spreadNow >= 0.08 * ctx.currATR else { return nil }

        let effectiveHorizon = ((ctx.timeframe == .m1) ? ExpiryHorizon.s180 : .s600).resolved(against: ctx.verifiedSlots)
        let quality = min(100.0, 77.0 + (42.0 - ctx.regime.chop14) * 0.40 + (ctx.bodyRatio - 0.55) * 25.0 + min(6.0, Double(priorSqueezeBars) * 1.5))

        if ctx.regime.kalmanVelocity > 0.0 && ema9Now > ema20Now && ctx.curr.close > ctx.curr.open && ctx.curr.close > ema9Now && ctx.curr.close > bbCurr.middle && ctx.curr.close > ctx.prev.high {
            let sweepConfirmed = ctx.lowerWickRatio >= 0.35
            guard !ctx.crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: sweepConfirmed), quality >= ctx.minQuality else { return nil }
            return RawStrategySetup(strategyID: .otcVolatilityCompressionBreak, direction: .call, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: sweepConfirmed, notes: "OTC Volatility Compression Break CALL")
        }
        if ctx.regime.kalmanVelocity < 0.0 && ema9Now < ema20Now && ctx.curr.close < ctx.curr.open && ctx.curr.close < ema9Now && ctx.curr.close < bbCurr.middle && ctx.curr.close < ctx.prev.low {
            let sweepConfirmed = ctx.upperWickRatio >= 0.35
            guard !ctx.crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: sweepConfirmed), quality >= ctx.minQuality else { return nil }
            return RawStrategySetup(strategyID: .otcVolatilityCompressionBreak, direction: .put, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: sweepConfirmed, notes: "OTC Volatility Compression Break PUT")
        }
        return nil
    }

    private static func evaluateStopHuntReclaim(_ ctx: OTCMarketContext) -> RawStrategySetup? {
        guard ctx.range >= 0.50 * ctx.currATR, let donchian = priorDonchianChannel(candles: ctx.candles, lookback: 20) else { return nil }
        let curr = ctx.curr, minPierce = 0.20 * ctx.currATR, step = psychologicalStep(for: curr.close)
        let strongTrend = (ctx.regime.regime == .trending && ctx.regime.chop14 < 38.2)
        let effectiveHorizon: ExpiryHorizon
        if let hl = ctx.regime.ouHalfLifeBars, hl.isFinite, hl > 0.0, hl <= 6.5 {
            effectiveHorizon = BinaryExpiryCalculator.resolveHorizonFromOU(halfLifeBars: min(hl, 6.0), signalTimeframe: ctx.timeframe, defaultHorizon: ctx.timeframe == .m1 ? .s60 : .s300, verifiedSlots: ctx.verifiedSlots).1
        } else {
            effectiveHorizon = ((ctx.timeframe == .m1) ? ExpiryHorizon.s120 : .s300).resolved(against: ctx.verifiedSlots)
        }
        let l5rPenalty = ctx.toxicReading.l5rRate * 10.0

        if !(strongTrend && ctx.regime.kalmanVelocity > 0.0) && ctx.upperWickRatio >= 0.40 && ctx.upperWick > ctx.lowerWick * 1.5 {
            let donchianPierce = curr.high - donchian.high
            let hitDonchianHigh = donchianPierce >= minPierce && curr.close < donchian.high
            let roundUpper = floor(curr.high / step) * step
            let roundPierce = curr.high - roundUpper
            let hitRoundUpper = roundUpper > 0.0 && roundPierce >= minPierce && curr.close < roundUpper && curr.open <= (roundUpper + 0.10 * ctx.currATR)
            if hitDonchianHigh || hitRoundUpper {
                guard !ctx.crowdTrap.blocks(direction: .put, hasConfirmedSweepReclaimWick: true) else { return nil }
                let maxPierceATR = max(hitDonchianHigh ? donchianPierce : 0.0, hitRoundUpper ? roundPierce : 0.0) / ctx.currATR
                let quality = min(max(76.0 + (ctx.upperWickRatio - 0.40) * 30.0 + min(8.0, max(0.0, maxPierceATR - 0.20) * 12.0) + ((hitDonchianHigh && hitRoundUpper) ? 6.0 : 0.0) + ((curr.close < curr.open) ? 3.0 : 0.0) - l5rPenalty, 0.0), 100.0)
                guard quality >= ctx.minQuality else { return nil }
                return RawStrategySetup(strategyID: .otcStopHuntReclaim, direction: .put, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: true, notes: "OTC Stop-Hunt Reclaim PUT")
            }
        }
        if !(strongTrend && ctx.regime.kalmanVelocity < 0.0) && ctx.lowerWickRatio >= 0.40 && ctx.lowerWick > ctx.upperWick * 1.5 {
            let donchianPierce = donchian.low - curr.low
            let hitDonchianLow = donchianPierce >= minPierce && curr.close > donchian.low
            let roundLower = ceil(curr.low / step) * step
            let roundPierce = roundLower - curr.low
            let hitRoundLower = roundLower > 0.0 && roundPierce >= minPierce && curr.close > roundLower && curr.open >= (roundLower - 0.10 * ctx.currATR)
            if hitDonchianLow || hitRoundLower {
                guard !ctx.crowdTrap.blocks(direction: .call, hasConfirmedSweepReclaimWick: true) else { return nil }
                let maxPierceATR = max(hitDonchianLow ? donchianPierce : 0.0, hitRoundLower ? roundPierce : 0.0) / ctx.currATR
                let quality = min(max(76.0 + (ctx.lowerWickRatio - 0.40) * 30.0 + min(8.0, max(0.0, maxPierceATR - 0.20) * 12.0) + ((hitDonchianLow && hitRoundLower) ? 6.0 : 0.0) + ((curr.close > curr.open) ? 3.0 : 0.0) - l5rPenalty, 0.0), 100.0)
                guard quality >= ctx.minQuality else { return nil }
                return RawStrategySetup(strategyID: .otcStopHuntReclaim, direction: .call, requestedExpiry: effectiveHorizon, setupQualityScore: quality, hasConfirmedSweepReclaimWick: true, notes: "OTC Stop-Hunt Reclaim CALL")
            }
        }
        return nil
    }

    private static func keltnerBand(at index: Int, ctx: OTCMarketContext, atrMultiplier: Double) -> KeltnerBand {
        let mid = ctx.ema20[index], width = max(ctx.atr14[index], eps) * atrMultiplier
        return KeltnerBand(middle: mid, upper: mid + width, lower: mid - width)
    }

    private static func isSqueezeOn(at index: Int, ctx: OTCMarketContext) -> Bool {
        guard let bb = VectorIndicators.bollingerBand(closes: ctx.closes, endIndex: index, period: 20, multiplier: 2.0) else { return false }
        let kc = keltnerBand(at: index, ctx: ctx, atrMultiplier: 1.5)
        return bb.upper < kc.upper && bb.lower > kc.lower
    }

    private static func priorDonchianChannel(candles: [ClosedCandle], lookback: Int) -> DonchianChannel? {
        let n = candles.count
        guard lookback >= 2, n > lookback else { return nil }
        var highest = -Double.greatestFiniteMagnitude, lowest = Double.greatestFiniteMagnitude
        for i in (n - 1 - lookback)..<(n - 1) {
            if candles[i].high.isFinite && candles[i].high > highest { highest = candles[i].high }
            if candles[i].low.isFinite && candles[i].low < lowest { lowest = candles[i].low }
        }
        guard highest.isFinite, lowest.isFinite, highest > lowest else { return nil }
        return DonchianChannel(high: highest, low: lowest)
    }

    private static func psychologicalStep(for price: Double) -> Double { price >= 50.0 ? 0.50 : 0.0050 }

    private static func computeHTFDriftBias(higherTFCandles: [ClosedCandle]?) -> TradeDirection? {
        guard let htf = higherTFCandles, htf.count >= 20 else { return nil }
        let (slope, r2) = VectorIndicators.linearRegressionR2(values: ContiguousArray(htf.map(\.close)), period: 20)
        guard r2 > 0.65 else { return nil }
        return slope >= 0.0 ? .call : .put
    }
}
