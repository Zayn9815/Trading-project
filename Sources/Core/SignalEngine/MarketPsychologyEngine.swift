import Foundation

public enum PsychologicalLevelStatus: Sendable, Equatable {
    case clear
    case magnetPinRisk(level: Double)
    case stopHuntReclaim(level: Double, direction: TradeDirection)

    public var level: Double? {
        switch self {
        case .clear: return nil
        case .magnetPinRisk(let level): return level
        case .stopHuntReclaim(let level, _): return level
        }
    }
}

public struct PsychologyReading: Sendable, Equatable {
    public let overallPsychologyScore: Double
    public let directionalBias: TradeDirection?
    public let biasStrength: Double
    public let herdTrapRisk: Double
    public let exhaustionClimaxScore: Double
    public let psychologicalLevelStatus: PsychologicalLevelStatus
    public let sessionPsychologyTag: String
    public let traderReadinessPenalty: Double
    public let vetoReasons: [String]
    public let rationaleSummary: String
    public let crowdedDirection: TradeDirection?
    public let crowdCallRatio: Double?
    public let exhaustionDirection: TradeDirection?
    public let isRolloverVacuum: Bool
    public let marketKind: MarketKind

    public init(
        overallPsychologyScore: Double,
        directionalBias: TradeDirection?,
        biasStrength: Double,
        herdTrapRisk: Double,
        exhaustionClimaxScore: Double,
        psychologicalLevelStatus: PsychologicalLevelStatus,
        sessionPsychologyTag: String,
        traderReadinessPenalty: Double,
        vetoReasons: [String],
        rationaleSummary: String,
        crowdedDirection: TradeDirection? = nil,
        crowdCallRatio: Double? = nil,
        exhaustionDirection: TradeDirection? = nil,
        isRolloverVacuum: Bool = false,
        marketKind: MarketKind = .live
    ) {
        self.overallPsychologyScore = overallPsychologyScore
        self.directionalBias = directionalBias
        self.biasStrength = biasStrength
        self.herdTrapRisk = herdTrapRisk
        self.exhaustionClimaxScore = exhaustionClimaxScore
        self.psychologicalLevelStatus = psychologicalLevelStatus
        self.sessionPsychologyTag = sessionPsychologyTag
        self.traderReadinessPenalty = traderReadinessPenalty
        self.vetoReasons = vetoReasons
        self.rationaleSummary = rationaleSummary
        self.crowdedDirection = crowdedDirection
        self.crowdCallRatio = crowdCallRatio
        self.exhaustionDirection = exhaustionDirection
        self.isRolloverVacuum = isRolloverVacuum
        self.marketKind = marketKind
    }

    public func alignmentMultiplier(for direction: TradeDirection) -> Double {
        let confirmedReclaim: Bool
        if case .stopHuntReclaim(_, let reclaimDir) = psychologicalLevelStatus {
            confirmedReclaim = (reclaimDir == direction)
        } else {
            confirmedReclaim = false
        }
        return alignmentMultiplier(for: direction, hasSweepReclaim: confirmedReclaim)
    }

    public func alignmentMultiplier(for direction: TradeDirection, hasSweepReclaim: Bool) -> Double {
        var multiplier = 1.0 + (biasStrength * direction.sign) * 0.18
        let dominantRetailShare = crowdCallRatio.map { max($0, 1.0 - $0) } ?? 0.5
        if let crowded = crowdedDirection, dominantRetailShare > MarketPsychologyEngine.crowdedSideThreshold {
            multiplier += (direction == crowded) ? -(marketKind == .otc ? 0.28 : 0.22) : (hasSweepReclaim ? 0.16 : 0.08)
        } else if let crowded = crowdedDirection, dominantRetailShare > 0.62 {
            multiplier += (direction == crowded) ? -0.08 : 0.04
        }
        switch psychologicalLevelStatus {
        case .clear: break
        case .magnetPinRisk: multiplier -= hasSweepReclaim ? 0.04 : 0.14
        case .stopHuntReclaim(_, let reclaimDir): multiplier += (reclaimDir == direction) ? 0.12 : -0.15
        }
        if exhaustionClimaxScore >= 65.0, let exhDir = exhaustionDirection {
            let severity = min(1.0, (exhaustionClimaxScore - 65.0) / 35.0)
            multiplier += (direction == exhDir) ? -(0.10 + 0.10 * severity) : (0.05 + 0.06 * severity)
        }
        if isRolloverVacuum { multiplier -= 0.30 }
        multiplier -= (min(max(traderReadinessPenalty, 0.0), 100.0) / 100.0) * 0.25
        return min(max(multiplier, 0.45), 1.25)
    }

    public func isVetoed(for direction: TradeDirection, hasSweepReclaim: Bool) -> (Bool, String?) {
        if isRolloverVacuum {
            return (true, "Rollover Liquidity Vacuum (21:55–22:10 UTC): institutional spreads & pin risk")
        }
        if traderReadinessPenalty >= 55.0 {
            let reason = vetoReasons.first(where: { $0.contains("Tilt Risk") || $0.contains("Reflex Fatigue") })
                ?? "Trader Readiness Veto: elevated tilt or reflex fatigue (\(Int(traderReadinessPenalty.rounded()))/100)"
            return (true, reason)
        }
        let dominantRetailShare = crowdCallRatio.map { max($0, 1.0 - $0) } ?? 0.5
        if let crowded = crowdedDirection, crowded == direction, (dominantRetailShare > MarketPsychologyEngine.crowdedSideThreshold || herdTrapRisk >= 65.0) {
            return (true, "Herd Trap Veto: chasing \(Int((dominantRetailShare * 100.0).rounded()))% crowded retail \(direction == .call ? "CALL" : "PUT") skew")
        }
        if case .magnetPinRisk(let level) = psychologicalLevelStatus, !hasSweepReclaim {
            return (true, "Psychological Pin-Risk Veto: price pinned near \(MarketPsychologyEngine.formatLevel(level)) without sweep-reclaim")
        }
        if case .stopHuntReclaim(let level, let reclaimDir) = psychologicalLevelStatus, reclaimDir != direction {
            return (true, "Stop-Hunt Reclaim Veto: signal opposes confirmed \(reclaimDir == .call ? "bullish" : "bearish") reclaim at \(MarketPsychologyEngine.formatLevel(level))")
        }
        if exhaustionClimaxScore >= 80.0, let exhDir = exhaustionDirection, exhDir == direction {
            return (true, "Exhaustion Climax Veto: chasing \(Int(exhaustionClimaxScore.rounded()))/100 \(direction == .call ? "bullish" : "bearish") blow-off fatigue")
        }
        return (false, nil)
    }
}

public enum MarketPsychologyEngine {
    private static let eps = 1e-12
    public static let crowdedSideThreshold: Double = 0.72

    public static func evaluate(
        candles: [ClosedCandle],
        regime: RegimeSnapshot,
        marketKind: MarketKind,
        crowdCallRatio: Double?,
        atr14: Double,
        consecutiveLosses: Int = 0,
        reflexLagMs: Double? = nil
    ) -> PsychologyReading {
        guard let curr = candles.last else {
            return PsychologyReading(
                overallPsychologyScore: 0.0, directionalBias: nil, biasStrength: 0.0, herdTrapRisk: 0.0,
                exhaustionClimaxScore: 0.0, psychologicalLevelStatus: .clear,
                sessionPsychologyTag: marketKind == .otc ? "OTC Synthetic Cycle" : "Insufficient Data",
                traderReadinessPenalty: 0.0, vetoReasons: ["Insufficient candle history for psychology evaluation"],
                rationaleSummary: "No closed candles available.", marketKind: marketKind
            )
        }

        let safeATR = resolvedSafeATR(atr14: atr14, candles: candles)
        let isRolloverVacuum = (marketKind == .live && regime.session == .rolloverBlackout)
        let sessionTag = classifySessionPsychologyTag(marketKind: marketKind, session: regime.session, candleOpenTime: curr.openTime)
        let herd = evaluateHerdTrap(crowdCallRatio: crowdCallRatio, marketKind: marketKind)
        let exhaustion = evaluateExhaustionClimax(candles: candles, regime: regime, safeATR: safeATR)
        let levelStatus = evaluatePsychologicalLevel(candle: curr, safeATR: safeATR)
        let readiness = evaluateTraderReadiness(consecutiveLosses: consecutiveLosses, reflexLagMs: reflexLagMs)

        var rawBias = herd.contrarianBias * 0.35
        if case .stopHuntReclaim(_, let reclaimDir) = levelStatus { rawBias += reclaimDir.sign * 0.30 }
        if exhaustion.score >= 45.0, let exhDir = exhaustion.exhaustedDirection {
            let fadeStrength = min(1.0, (exhaustion.score - 35.0) / 65.0)
            let regimeScale: Double = (regime.regime == .meanReverting || exhaustion.hasCapitulationWick) ? 1.0 : 0.55
            rawBias += (-exhDir.sign) * fadeStrength * regimeScale * 0.25
        }
        switch regime.regime {
        case .trending:
            if regime.kalmanVelocity > eps { rawBias += 0.10 }
            else if regime.kalmanVelocity < -eps { rawBias -= 0.10 }
        case .meanReverting:
            if abs(regime.kalmanInnovationZ) >= 1.5 { rawBias += (regime.kalmanInnovationZ > 0 ? -0.10 : 0.10) }
        case .chopOrRandomWalk:
            break
        }

        let biasStrength = clamp(sanitize(rawBias), min: -1.0, max: 1.0)
        let directionalBias: TradeDirection? = biasStrength >= 0.12 ? .call : (biasStrength <= -0.12 ? .put : nil)

        var vetoReasons: [String] = []
        if isRolloverVacuum { vetoReasons.append("Rollover Liquidity Vacuum (21:55–22:10 UTC)") }
        vetoReasons.append(contentsOf: readiness.vetoReasons)
        if let crowded = herd.crowdedDirection, herd.risk >= 65.0, let rawRatio = herd.clampedRatio {
            vetoReasons.append("Herd Trap Alert: \(Int((max(rawRatio, 1.0 - rawRatio) * 100.0).rounded()))% retail crowded on \(crowded == .call ? "CALL" : "PUT") side")
        }
        if case .magnetPinRisk(let level) = levelStatus { vetoReasons.append("Magnet Pin Risk near \(formatLevel(level))") }
        if exhaustion.score >= 80.0, let exhDir = exhaustion.exhaustedDirection {
            vetoReasons.append("Exhaustion Climax (\(Int(exhaustion.score.rounded()))/100): avoid chasing \(exhDir == .call ? "bullish" : "bearish") blow-off")
        }

        var score = 55.0 + abs(biasStrength) * 20.0
        switch levelStatus {
        case .stopHuntReclaim: score += 15.0
        case .magnetPinRisk: score -= 15.0
        case .clear: score += 3.0
        }
        if herd.risk >= 65.0 {
            let hasContrarianConfirm: Bool
            if case .stopHuntReclaim(_, let reclaimDir) = levelStatus, reclaimDir != herd.crowdedDirection { hasContrarianConfirm = true }
            else if exhaustion.hasCapitulationWick && exhaustion.exhaustedDirection == herd.crowdedDirection { hasContrarianConfirm = true }
            else { hasContrarianConfirm = false }
            score += hasContrarianConfirm ? 12.0 : -8.0
        }
        if isRolloverVacuum { score -= 30.0 }
        else if marketKind == .live {
            switch regime.session {
            case .londonNYOverlap: score += 8.0
            case .london: score += (sessionTag == "London Open Judas Swing") ? -4.0 : 6.0
            case .asian: score += (regime.regime == .meanReverting) ? 6.0 : -4.0
            case .lateNY: score -= 2.0
            case .rolloverBlackout: score -= 30.0
            }
        } else {
            score += (regime.regime == .chopOrRandomWalk) ? -8.0 : 2.0
        }
        if regime.regime == .chopOrRandomWalk { score -= 10.0 }
        score -= readiness.penalty * 0.45
        let overallScore = clamp(sanitize(score), min: 0.0, max: 100.0)

        let rationale = "\(sessionTag) | Bias \(String(format: "%+.2f", biasStrength)) | HerdRisk \(Int(herd.risk.rounded()))% | Climax \(Int(exhaustion.score.rounded()))%"
        return PsychologyReading(
            overallPsychologyScore: overallScore, directionalBias: directionalBias, biasStrength: biasStrength,
            herdTrapRisk: herd.risk, exhaustionClimaxScore: exhaustion.score, psychologicalLevelStatus: levelStatus,
            sessionPsychologyTag: sessionTag, traderReadinessPenalty: readiness.penalty, vetoReasons: vetoReasons,
            rationaleSummary: rationale, crowdedDirection: herd.crowdedDirection, crowdCallRatio: herd.clampedRatio,
            exhaustionDirection: exhaustion.exhaustedDirection, isRolloverVacuum: isRolloverVacuum, marketKind: marketKind
        )
    }

    private struct HerdAssessment { let risk: Double; let crowdedDirection: TradeDirection?; let clampedRatio: Double?; let contrarianBias: Double }

    private static func evaluateHerdTrap(crowdCallRatio: Double?, marketKind: MarketKind) -> HerdAssessment {
        guard let raw = crowdCallRatio, raw.isFinite else { return HerdAssessment(risk: 0.0, crowdedDirection: nil, clampedRatio: nil, contrarianBias: 0.0) }
        let ratio = clamp(raw, min: 0.0, max: 1.0)
        let dominantShare = max(ratio, 1.0 - ratio)
        let crowdedDirection: TradeDirection? = ratio >= 0.58 ? .call : (ratio <= 0.42 ? .put : nil)
        var risk: Double
        if dominantShare <= 0.58 { risk = ((dominantShare - 0.50) / 0.08) * 15.0 }
        else if dominantShare <= crowdedSideThreshold { risk = 15.0 + ((dominantShare - 0.58) / (crowdedSideThreshold - 0.58)) * 50.0 }
        else { risk = 65.0 + ((dominantShare - crowdedSideThreshold) / 0.16) * 35.0 }
        if marketKind == .otc && dominantShare > 0.62 { risk *= 1.10 }
        risk = clamp(sanitize(risk), min: 0.0, max: 100.0)
        var contrarianBias = 0.0
        if let crowded = crowdedDirection, dominantShare > 0.62 {
            contrarianBias = -crowded.sign * clamp((dominantShare - 0.62) / 0.23, min: 0.0, max: 1.0)
        }
        return HerdAssessment(risk: risk, crowdedDirection: crowdedDirection, clampedRatio: ratio, contrarianBias: contrarianBias)
    }

    private struct ExhaustionAssessment { let score: Double; let exhaustedDirection: TradeDirection?; let hasCapitulationWick: Bool }

    private static func evaluateExhaustionClimax(candles: [ClosedCandle], regime: RegimeSnapshot, safeATR: Double) -> ExhaustionAssessment {
        guard let curr = candles.last else { return ExhaustionAssessment(score: 0.0, exhaustedDirection: nil, hasCapitulationWick: false) }
        let recent = Array(candles.suffix(10)), count = recent.count
        let currRange = max(curr.high - curr.low, eps), currBody = abs(curr.close - curr.open)
        let upperWickRatio = max(0.0, curr.high - max(curr.open, curr.close)) / currRange
        let lowerWickRatio = max(0.0, min(curr.open, curr.close) - curr.low) / currRange
        let bodyRatio = currBody / currRange

        let effectiveBullStreak = max(trailingColorStreak(in: recent, endingAt: count - 1, isBullish: true, minBody: 0.20 * safeATR), count >= 2 ? trailingColorStreak(in: recent, endingAt: count - 2, isBullish: true, minBody: 0.20 * safeATR) : 0)
        let effectiveBearStreak = max(trailingColorStreak(in: recent, endingAt: count - 1, isBullish: false, minBody: 0.20 * safeATR), count >= 2 ? trailingColorStreak(in: recent, endingAt: count - 2, isBullish: false, minBody: 0.20 * safeATR) : 0)

        let exhaustedDirection: TradeDirection?
        let dominantStreak: Int
        if effectiveBullStreak > effectiveBearStreak && effectiveBullStreak >= 2 { exhaustedDirection = .call; dominantStreak = effectiveBullStreak }
        else if effectiveBearStreak > effectiveBullStreak && effectiveBearStreak >= 2 { exhaustedDirection = .put; dominantStreak = effectiveBearStreak }
        else if upperWickRatio >= 0.45 && currRange >= 1.2 * safeATR { exhaustedDirection = .call; dominantStreak = 1 }
        else if lowerWickRatio >= 0.45 && currRange >= 1.2 * safeATR { exhaustedDirection = .put; dominantStreak = 1 }
        else { exhaustedDirection = nil; dominantStreak = 0 }

        var score = dominantStreak >= 5 ? 42.0 : (dominantStreak == 4 ? 32.0 : (dominantStreak == 3 ? 20.0 : (dominantStreak == 2 ? 8.0 : 0.0)))
        if count >= 3 {
            let last3 = recent.suffix(3)
            let netDisp = abs(last3.last!.close - last3.first!.open) / safeATR
            if netDisp > 1.6 { score += min(18.0, (netDisp - 1.6) * 12.0) }
            let r0 = max(recent[count - 3].high - recent[count - 3].low, eps)
            let r1 = max(recent[count - 2].high - recent[count - 2].low, eps)
            if currRange > r1 && r1 > r0 && (currRange / safeATR) > 1.35 { score += 10.0 }
        }
        if (currRange / safeATR) > 1.75 { score += min(10.0, ((currRange / safeATR) - 1.75) * 10.0) }
        var hasCapitulationWick = false
        if let dir = exhaustedDirection {
            let rej = (dir == .call) ? upperWickRatio : lowerWickRatio
            if rej >= 0.35 {
                hasCapitulationWick = true
                score += 15.0 + min(15.0, (rej - 0.35) * 45.0) + (bodyRatio <= 0.35 ? 6.0 : 0.0)
            }
        }
        let absZ = abs(sanitize(regime.kalmanInnovationZ))
        if absZ > 2.0 { score += min(10.0, (absZ - 2.0) * 6.0) }
        return ExhaustionAssessment(score: clamp(sanitize(score), min: 0.0, max: 100.0), exhaustedDirection: exhaustedDirection, hasCapitulationWick: hasCapitulationWick)
    }

    private static func trailingColorStreak(in candles: [ClosedCandle], endingAt endIndex: Int, isBullish: Bool, minBody: Double) -> Int {
        guard endIndex >= 0, endIndex < candles.count else { return 0 }
        var streak = 0, idx = endIndex
        while idx >= 0 {
            let delta = candles[idx].close - candles[idx].open
            if isBullish ? (delta >= minBody) : (-delta >= minBody) { streak += 1; idx -= 1 } else { break }
        }
        return streak
    }

    private static func evaluatePsychologicalLevel(candle: ClosedCandle, safeATR: Double) -> PsychologicalLevelStatus {
        guard candle.close.isFinite, candle.close > 0 else { return .clear }
        let quarterStep = psychologicalQuarterStep(for: candle.close)
        let nearestIndex = (candle.close / quarterStep).rounded()
        let nearestLevel = nearestIndex * quarterStep
        let pinRadius = (Int(abs(nearestIndex)) % 2 == 0 ? 0.18 : 0.12) * safeATR
        let sweepClearance = 0.02 * safeATR
        let range = max(candle.high - candle.low, eps)
        let upperWickRatio = max(0.0, candle.high - max(candle.open, candle.close)) / range
        let lowerWickRatio = max(0.0, min(candle.open, candle.close) - candle.low) / range

        let sweptBelow = candle.low < (nearestLevel - sweepClearance) && candle.close > nearestLevel && lowerWickRatio >= 0.32
        let sweptAbove = candle.high > (nearestLevel + sweepClearance) && candle.close < nearestLevel && upperWickRatio >= 0.32
        if sweptBelow && !sweptAbove { return .stopHuntReclaim(level: nearestLevel, direction: .call) }
        if sweptAbove && !sweptBelow { return .stopHuntReclaim(level: nearestLevel, direction: .put) }
        if abs(candle.close - nearestLevel) <= pinRadius { return .magnetPinRisk(level: nearestLevel) }
        return .clear
    }

    public static func psychologicalQuarterStep(for price: Double) -> Double {
        if price >= 10_000.0 { return 25.0 }
        if price >= 500.0 { return 2.50 }
        if price >= 50.0 { return 0.25 }
        if price >= 5.0 { return 0.025 }
        return 0.0025
    }

    public static func classifySessionPsychologyTag(marketKind: MarketKind, session: TradingSession, candleOpenTime: TimeInterval) -> String {
        if marketKind == .otc { return "OTC Synthetic Cycle" }
        switch session {
        case .rolloverBlackout: return "Rollover Liquidity Vacuum"
        case .asian: return "Asian Mean-Reversion Range"
        case .london:
            let m = utcMinuteOfDay(for: candleOpenTime)
            return (m >= 420 && m < 510) ? "London Open Judas Swing" : "London Institutional Expansion"
        case .londonNYOverlap: return "NY Overlap Institutional Flow"
        case .lateNY: return "Late-NY Liquidity Fade"
        }
    }

    private struct ReadinessAssessment { let penalty: Double; let vetoReasons: [String] }

    private static func evaluateTraderReadiness(consecutiveLosses: Int, reflexLagMs: Double?) -> ReadinessAssessment {
        let losses = max(0, consecutiveLosses)
        var reasons: [String] = []
        let lossPenalty: Double
        switch losses {
        case 0: lossPenalty = 0.0
        case 1: lossPenalty = 8.0
        case 2: lossPenalty = 25.0
        default:
            lossPenalty = min(80.0, 55.0 + Double(losses - 3) * 10.0)
            reasons.append("Tilt Risk: \(losses) consecutive losses — raise bar / cooldown active")
        }
        var lagPenalty = 0.0
        if let rawLag = reflexLagMs, rawLag.isFinite, rawLag > 0 {
            if rawLag > 4_000.0 {
                lagPenalty = 45.0; reasons.append("Severe Reflex Fatigue (\(Int(rawLag.rounded()))ms tap lag)")
            } else if rawLag > 2_500.0 {
                lagPenalty = 20.0 + ((rawLag - 2_500.0) / 1_500.0) * 20.0
                if rawLag >= 3_500.0 { reasons.append("Severe Reflex Fatigue (\(Int(rawLag.rounded()))ms tap lag)") }
            } else if rawLag > 1_500.0 {
                lagPenalty = ((rawLag - 1_500.0) / 1_000.0) * 20.0
            }
        }
        return ReadinessAssessment(penalty: clamp(sanitize(lossPenalty + lagPenalty), min: 0.0, max: 100.0), vetoReasons: reasons)
    }

    public static func formatLevel(_ level: Double) -> String {
        if level >= 500.0 { return String(format: "%.2f", level) }
        if level >= 50.0 { return String(format: "%.3f", level) }
        return String(format: "%.5f", level)
    }

    private static func resolvedSafeATR(atr14: Double, candles: [ClosedCandle]) -> Double {
        if atr14.isFinite, atr14 > eps { return atr14 }
        let ranges = candles.suffix(14).map { max($0.high - $0.low, 0.0) }.filter(\.isFinite)
        let avg = ranges.isEmpty ? 0.0 : ranges.reduce(0, +) / Double(ranges.count)
        return max(avg, eps)
    }

    private static func utcMinuteOfDay(for epoch: TimeInterval) -> Int {
        guard epoch.isFinite else { return 0 }
        let secInDay = Int(epoch.truncatingRemainder(dividingBy: 86_400.0))
        return ((secInDay >= 0 ? secInDay : secInDay + 86_400) / 60)
    }

    private static func sanitize(_ v: Double) -> Double { v.isFinite ? v : 0.0 }
    private static func clamp(_ v: Double, min lo: Double, max hi: Double) -> Double { Swift.min(Swift.max(v, lo), hi) }
}
