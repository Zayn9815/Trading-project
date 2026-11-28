import Foundation

public struct BayesianLogOddsBreakdown: Sendable, Equatable {
    public let priorLogOdds: Double
    public let strategyEvidenceLogOdds: Double
    public let mathLogOdds: Double
    public let psychologyLogOdds: Double
    public let domLogOdds: Double
    public let posteriorLogOdds: Double
}

public struct ConsensusVerdict: Sendable, Equatable {
    public let selectedSetup: RawStrategySetup?
    public let direction: TradeDirection?
    public let convictionScore: Double
    public let bayesianWinProbability: Double
    public let agreementRatio: Double
    public let callVotes: Int
    public let putVotes: Int
    public let agreeingStrategies: [StrategyID]
    public let conflictingStrategies: [StrategyID]
    public let mathConfidenceScore: Double
    public let psychologyConfidenceScore: Double
    public let domConfirmationScore: Double
    public let vetoReasons: [String]
    public let recommendedExpiry: ExpiryHorizon
    public let logOddsBreakdown: BayesianLogOddsBreakdown
    public var isTradeable: Bool { selectedSetup != nil && direction != nil && vetoReasons.isEmpty }
    public var totalVotes: Int { callVotes + putVotes }
}

public struct ConsensusMathContext: Sendable, Equatable {
    public let regime: RegimeSnapshot
    public let permutationEntropy: Double
    public let kalmanAcceleration: Double
    public let garchVolatilityRatio: Double
    public let garchVolatilityZScore: Double?
    public init(regime: RegimeSnapshot, permutationEntropy: Double, kalmanAcceleration: Double = 0.0, garchVolatilityRatio: Double = 1.0, garchVolatilityZScore: Double? = nil) {
        self.regime = regime; self.permutationEntropy = permutationEntropy; self.kalmanAcceleration = kalmanAcceleration
        self.garchVolatilityRatio = garchVolatilityRatio; self.garchVolatilityZScore = garchVolatilityZScore
    }
}

public struct ConsensusPsychologyContext: Sendable, Equatable {
    public let crowdTrap: CrowdTrapReading?
    public let isHerdTrapAgainstCall: Bool
    public let isHerdTrapAgainstPut: Bool
    public let roundNumberReclaimDirection: TradeDirection?
    public let climaxExhaustionDirection: TradeDirection?
    public let traderFatigueScore: Double
    public let isUnderCautionMode: Bool
    public init(crowdTrap: CrowdTrapReading? = nil, isHerdTrapAgainstCall: Bool = false, isHerdTrapAgainstPut: Bool = false, roundNumberReclaimDirection: TradeDirection? = nil, climaxExhaustionDirection: TradeDirection? = nil, traderFatigueScore: Double = 0.0, isUnderCautionMode: Bool = false) {
        self.crowdTrap = crowdTrap; self.isHerdTrapAgainstCall = isHerdTrapAgainstCall; self.isHerdTrapAgainstPut = isHerdTrapAgainstPut
        self.roundNumberReclaimDirection = roundNumberReclaimDirection; self.climaxExhaustionDirection = climaxExhaustionDirection
        self.traderFatigueScore = traderFatigueScore; self.isUnderCautionMode = isUnderCautionMode
    }
}

public struct ConsensusDOMContext: Sendable, Equatable {
    public let isAvailable: Bool
    public let isMarketOpen: Bool
    public let domPrice: Double?
    public let domPayoutDecimal: Double?
    public let domCallSentimentRatio: Double?
    public let staleAgeSeconds: Double?
    public init(isAvailable: Bool, isMarketOpen: Bool = true, domPrice: Double? = nil, domPayoutDecimal: Double? = nil, domCallSentimentRatio: Double? = nil, staleAgeSeconds: Double? = nil) {
        self.isAvailable = isAvailable; self.isMarketOpen = isMarketOpen; self.domPrice = domPrice
        self.domPayoutDecimal = domPayoutDecimal; self.domCallSentimentRatio = domCallSentimentRatio; self.staleAgeSeconds = staleAgeSeconds
    }
    public static let unavailable = ConsensusDOMContext(isAvailable: false, isMarketOpen: true)
}

public struct ConsensusEvaluationInput: Sendable, Equatable {
    public let setups: [RawStrategySetup]
    public let marketKind: MarketKind
    public let calibratedWinProb: Double
    public let calibratedWinProbByStrategy: [StrategyID: Double]
    public let payoutDecimal: Double
    public let payoutFloor: Double
    public let atr14: Double
    public let wsReferencePrice: Double
    public let verifiedExpirySlots: Set<ExpiryHorizon>
    public let math: ConsensusMathContext
    public let psychology: ConsensusPsychologyContext
    public let dom: ConsensusDOMContext
    public init(setups: [RawStrategySetup], marketKind: MarketKind, calibratedWinProb: Double, calibratedWinProbByStrategy: [StrategyID: Double] = [:], payoutDecimal: Double, payoutFloor: Double, atr14: Double, wsReferencePrice: Double, verifiedExpirySlots: Set<ExpiryHorizon>, math: ConsensusMathContext, psychology: ConsensusPsychologyContext, dom: ConsensusDOMContext) {
        self.setups = setups; self.marketKind = marketKind; self.calibratedWinProb = calibratedWinProb; self.calibratedWinProbByStrategy = calibratedWinProbByStrategy
        self.payoutDecimal = payoutDecimal; self.payoutFloor = payoutFloor; self.atr14 = atr14; self.wsReferencePrice = wsReferencePrice
        self.verifiedExpirySlots = verifiedExpirySlots; self.math = math; self.psychology = psychology; self.dom = dom
    }
}

public struct ConsensusConfiguration: Sendable, Equatable {
    public let minAgreementRatio: Double
    public let maxPermutationEntropy: Double
    public let domPriceMatchATR: Double
    public let domHardVetoDivergenceATR: Double
    public let minConvictionNormal: Double
    public let minConvictionCautionOrFatigue: Double
    public let fatigueCautionThreshold: Double
    public let correlatedThemeDecay: Double
    public let domFreshnessMaxSeconds: Double
    public static let `default` = ConsensusConfiguration(minAgreementRatio: 0.70, maxPermutationEntropy: 0.92, domPriceMatchATR: 0.25, domHardVetoDivergenceATR: 0.50, minConvictionNormal: 68.0, minConvictionCautionOrFatigue: 74.0, fatigueCautionThreshold: 0.55, correlatedThemeDecay: 0.55, domFreshnessMaxSeconds: 8.0)
}

public enum SignalConsensusEngine: Sendable {
    public static func logit(_ probability: Double) -> Double {
        let p = min(max(probability, 1e-6), 1.0 - 1e-6)
        return log(p / (1.0 - p))
    }

    public static func sigmoid(_ logOdds: Double) -> Double {
        1.0 / (1.0 + exp(-min(max(logOdds, -20.0), 20.0)))
    }

    public static func evaluate(_ input: ConsensusEvaluationInput, config: ConsensusConfiguration = .default) -> ConsensusVerdict {
        let zeroBreakdown = BayesianLogOddsBreakdown(priorLogOdds: logit(input.calibratedWinProb), strategyEvidenceLogOdds: 0, mathLogOdds: 0, psychologyLogOdds: 0, domLogOdds: 0, posteriorLogOdds: logit(input.calibratedWinProb))
        let defaultExpiry = ExpiryHorizon.s300.resolved(against: input.verifiedExpirySlots)

        guard !input.setups.isEmpty else {
            return ConsensusVerdict(selectedSetup: nil, direction: nil, convictionScore: 0, bayesianWinProbability: input.calibratedWinProb, agreementRatio: 0, callVotes: 0, putVotes: 0, agreeingStrategies: [], conflictingStrategies: [], mathConfidenceScore: 0, psychologyConfidenceScore: 0, domConfirmationScore: 0, vetoReasons: ["No strategy setups triggered"], recommendedExpiry: defaultExpiry, logOddsBreakdown: zeroBreakdown)
        }

        let callSetups = input.setups.filter { $0.direction == .call }
        let putSetups = input.setups.filter { $0.direction == .put }
        let callVotes = callSetups.count, putVotes = putSetups.count, total = callVotes + putVotes
        let dominantDir: TradeDirection = callVotes >= putVotes ? .call : .put
        let agreeing = dominantDir == .call ? callSetups : putSetups
        let conflicting = dominantDir == .call ? putSetups : callSetups
        let agreementRatio = Double(agreeing.count) / Double(max(1, total))

        var vetoes: [String] = []
        if !conflicting.isEmpty && agreementRatio < config.minAgreementRatio {
            vetoes.append("Conflicting strategy signals (\(callVotes) CALL vs \(putVotes) PUT) — skipped to prevent whipsaw")
        }
        if input.math.permutationEntropy > config.maxPermutationEntropy {
            vetoes.append("High market entropy (\(String(format: "%.2f", input.math.permutationEntropy))) / random noise")
        }
        if input.dom.isAvailable && !input.dom.isMarketOpen {
            vetoes.append("DOM reports market closed or disconnected")
        }
        if input.dom.isAvailable, let domPrice = input.dom.domPrice, input.atr14 > 1e-12, abs(domPrice - input.wsReferencePrice) > (config.domHardVetoDivergenceATR * input.atr14) {
            vetoes.append("DOM/WebSocket price divergence exceeds \(config.domHardVetoDivergenceATR)x ATR")
        }

        let bestSetup = agreeing.max { $0.setupQualityScore < $1.setupQualityScore } ?? input.setups[0]
        let hasReclaim = agreeing.contains(where: \.hasConfirmedSweepReclaimWick)
        if let ct = input.psychology.crowdTrap, ct.blocks(direction: dominantDir, hasConfirmedSweepReclaimWick: hasReclaim) {
            vetoes.append("Crowd-Trap veto on \(dominantDir.rawValue.uppercased())")
        }
        if (dominantDir == .call && input.psychology.isHerdTrapAgainstCall) || (dominantDir == .put && input.psychology.isHerdTrapAgainstPut) {
            vetoes.append("Retail herd-trap skew veto on \(dominantDir.rawValue.uppercased())")
        }

        // Bayesian Log-Odds Fusion
        let priorProb = input.calibratedWinProbByStrategy[bestSetup.strategyID] ?? input.calibratedWinProb
        let priorLO = logit(priorProb)
        var stratLO = 0.0
        for (idx, s) in agreeing.sorted(by: { $0.setupQualityScore > $1.setupQualityScore }).enumerated() {
            let decay = pow(config.correlatedThemeDecay, Double(idx))
            stratLO += ((s.setupQualityScore - 65.0) / 100.0) * 0.65 * decay
        }

        var mathLO = (1.0 - input.math.permutationEntropy) * 0.35
        if (dominantDir == .call && input.math.regime.kalmanVelocity > 0) || (dominantDir == .put && input.math.regime.kalmanVelocity < 0) { mathLO += 0.15 }
        if (dominantDir == .call && input.math.kalmanAcceleration > 0) || (dominantDir == .put && input.math.kalmanAcceleration < 0) { mathLO += 0.08 }
        if input.math.garchVolatilityRatio > 2.2 { mathLO -= 0.18 }
        let mathScore = min(max(55.0 + mathLO * 65.0, 0.0), 100.0)

        var psychLO = 0.0
        if input.psychology.roundNumberReclaimDirection == dominantDir { psychLO += 0.18 }
        if input.psychology.climaxExhaustionDirection == dominantDir { psychLO += 0.12 }
        psychLO -= input.psychology.traderFatigueScore * 0.20
        let psychScore = min(max(60.0 + psychLO * 75.0, 0.0), 100.0)

        var domLO = 0.0
        var domScore = 50.0
        if input.dom.isAvailable && input.dom.isMarketOpen {
            let freshnessScale = (input.dom.staleAgeSeconds ?? 0.0) <= config.domFreshnessMaxSeconds ? 1.0 : 0.4
            if let dp = input.dom.domPrice, input.atr14 > 1e-12, abs(dp - input.wsReferencePrice) <= config.domPriceMatchATR * input.atr14 {
                domLO += 0.12 * freshnessScale; domScore += 25.0 * freshnessScale
            }
            if let pay = input.dom.domPayoutDecimal, pay >= input.payoutFloor {
                domLO += 0.08 * freshnessScale; domScore += 15.0 * freshnessScale
            }
        }
        domScore = min(max(domScore, 0.0), 100.0)

        let postLO = priorLO + stratLO + mathLO + psychLO + domLO
        let postProb = sigmoid(postLO)
        let conviction = min(max((postProb - 0.45) * 200.0 + (agreementRatio - 0.5) * 25.0 + Double(agreeing.count - 1) * 5.0, 0.0), 100.0)

        let minConv = (input.psychology.isUnderCautionMode || input.psychology.traderFatigueScore >= config.fatigueCautionThreshold)
            ? config.minConvictionCautionOrFatigue
            : config.minConvictionNormal
        if conviction < minConv {
            vetoes.append("Insufficient conviction (\(Int(round(conviction)))% < \(Int(round(minConv)))% floor)")
        }

        let breakdown = BayesianLogOddsBreakdown(priorLogOdds: priorLO, strategyEvidenceLogOdds: stratLO, mathLogOdds: mathLO, psychologyLogOdds: psychLO, domLogOdds: domLO, posteriorLogOdds: postLO)
        let recExpiry = bestSetup.requestedExpiry.resolved(against: input.verifiedExpirySlots)

        return ConsensusVerdict(
            selectedSetup: vetoes.isEmpty ? bestSetup : nil,
            direction: vetoes.isEmpty ? dominantDir : nil,
            convictionScore: conviction,
            bayesianWinProbability: postProb,
            agreementRatio: agreementRatio,
            callVotes: callVotes,
            putVotes: putVotes,
            agreeingStrategies: agreeing.map(\.strategyID),
            conflictingStrategies: conflicting.map(\.strategyID),
            mathConfidenceScore: mathScore,
            psychologyConfidenceScore: psychScore,
            domConfirmationScore: domScore,
            vetoReasons: vetoes,
            recommendedExpiry: recExpiry,
            logOddsBreakdown: breakdown
        )
    }

    public static func selectBestVerdict(from verdicts: [ConsensusVerdict]) -> ConsensusVerdict? {
        verdicts.filter(\.isTradeable).max { lhs, rhs in
            if lhs.convictionScore != rhs.convictionScore { return lhs.convictionScore < rhs.convictionScore }
            return lhs.bayesianWinProbability < rhs.bayesianWinProbability
        }
    }
}
