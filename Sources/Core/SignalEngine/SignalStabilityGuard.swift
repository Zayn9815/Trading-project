import Foundation

public enum SignalEvaluationPhase: String, Sendable, Codable, Hashable {
    case formingPreClose
    case formingIntrabar
    case closedCandle
    case manualScan
}

public struct CandleLockKey: Sendable, Hashable {
    public let symbol: String
    public let timeframe: Timeframe
    public let candleOpenTime: TimeInterval

    public init(symbol: String, timeframe: Timeframe, candleOpenTime: TimeInterval) {
        self.symbol = symbol
        self.timeframe = timeframe
        self.candleOpenTime = candleOpenTime
    }
}

public struct CandleDirectionLock: Sendable, Equatable {
    public let key: CandleLockKey
    public let direction: TradeDirection
    public let lockedAtServerEpoch: TimeInterval
    public let lockedPhase: SignalEvaluationPhase
    public let lockedQualityScore: Double
    public let hasEmittedConfirmedSignal: Bool

    public init(
        key: CandleLockKey,
        direction: TradeDirection,
        lockedAtServerEpoch: TimeInterval,
        lockedPhase: SignalEvaluationPhase,
        lockedQualityScore: Double,
        hasEmittedConfirmedSignal: Bool
    ) {
        self.key = key
        self.direction = direction
        self.lockedAtServerEpoch = lockedAtServerEpoch
        self.lockedPhase = lockedPhase
        self.lockedQualityScore = lockedQualityScore
        self.hasEmittedConfirmedSignal = hasEmittedConfirmedSignal
    }
}

public enum StabilityRejectionReason: Sendable, Equatable {
    case oppositeDirectionLocked(existing: TradeDirection, proposed: TradeDirection)
    case candleAlreadyEmitted(direction: TradeDirection)
    case symbolCooldownActive(remainingSeconds: TimeInterval)
    case insufficientReversalHysteresis(requiredMargin: Double, actualScore: Double)
    case unconfirmedMidCandleFlip(existing: TradeDirection, proposed: TradeDirection)
}

public enum StabilityDecision: Sendable, Equatable {
    case approved(lock: CandleDirectionLock)
    case rejected(reason: StabilityRejectionReason)

    public var isApproved: Bool {
        if case .approved = self { return true }
        return false
    }
}

public struct SignalStabilityConfig: Sendable, Equatable {
    public let sameDirectionCooldownSeconds: TimeInterval
    public let oppositeDirectionCooldownSeconds: TimeInterval
    public let reversalHysteresisMargin: Double
    public let minimumBaselineQualityScore: Double
    public let maxRetainedLocks: Int

    public init(
        sameDirectionCooldownSeconds: TimeInterval = 55.0,
        oppositeDirectionCooldownSeconds: TimeInterval = 115.0,
        reversalHysteresisMargin: Double = 0.12,
        minimumBaselineQualityScore: Double = 0.0,
        maxRetainedLocks: Int = 256
    ) {
        self.sameDirectionCooldownSeconds = sameDirectionCooldownSeconds
        self.oppositeDirectionCooldownSeconds = oppositeDirectionCooldownSeconds
        self.reversalHysteresisMargin = reversalHysteresisMargin
        self.minimumBaselineQualityScore = minimumBaselineQualityScore
        self.maxRetainedLocks = maxRetainedLocks
    }
}

public struct SignalStabilitySnapshot: Sendable, Equatable {
    public let activeLockCount: Int
    public let totalApprovedCount: Int
    public let totalFlipRejections: Int
    public let totalCooldownRejections: Int
    public let totalHysteresisRejections: Int
}

public actor SignalStabilityGuard {
    private struct LastSymbolSignal: Sendable {
        let direction: TradeDirection
        let timeframe: Timeframe
        let candleOpenTime: TimeInterval
        let emittedAtServerEpoch: TimeInterval
        let qualityScore: Double
    }

    private let config: SignalStabilityConfig
    private var candleLocks: [CandleLockKey: CandleDirectionLock] = [:]
    private var lastConfirmedBySymbol: [String: LastSymbolSignal] = [:]

    private var totalApprovedCount: Int = 0
    private var totalFlipRejections: Int = 0
    private var totalCooldownRejections: Int = 0
    private var totalHysteresisRejections: Int = 0

    public init(config: SignalStabilityConfig = SignalStabilityConfig()) {
        self.config = config
    }

    public func evaluateAndLock(
        symbol: String,
        timeframe: Timeframe,
        candleOpenTime: TimeInterval,
        direction: TradeDirection,
        phase: SignalEvaluationPhase,
        qualityScore: Double,
        nowServerEpoch: TimeInterval,
        commitAsEmitted: Bool
    ) -> StabilityDecision {
        let key = CandleLockKey(symbol: symbol, timeframe: timeframe, candleOpenTime: candleOpenTime)

        if let existing = candleLocks[key] {
            if existing.direction != direction {
                totalFlipRejections += 1
                if phase != .closedCandle {
                    return .rejected(reason: .unconfirmedMidCandleFlip(existing: existing.direction, proposed: direction))
                }
                return .rejected(reason: .oppositeDirectionLocked(existing: existing.direction, proposed: direction))
            }

            if existing.hasEmittedConfirmedSignal {
                return .rejected(reason: .candleAlreadyEmitted(direction: existing.direction))
            }

            if commitAsEmitted {
                if let rejection = checkSymbolCooldownAndHysteresis(
                    symbol: symbol,
                    timeframe: timeframe,
                    direction: direction,
                    qualityScore: qualityScore,
                    nowServerEpoch: nowServerEpoch
                ) {
                    return .rejected(reason: rejection)
                }

                let updated = CandleDirectionLock(
                    key: key,
                    direction: existing.direction,
                    lockedAtServerEpoch: existing.lockedAtServerEpoch,
                    lockedPhase: phase,
                    lockedQualityScore: max(existing.lockedQualityScore, qualityScore),
                    hasEmittedConfirmedSignal: true
                )
                candleLocks[key] = updated
                recordConfirmedSignal(
                    symbol: symbol,
                    timeframe: timeframe,
                    candleOpenTime: candleOpenTime,
                    direction: direction,
                    qualityScore: updated.lockedQualityScore,
                    nowServerEpoch: nowServerEpoch
                )
                totalApprovedCount += 1
                return .approved(lock: updated)
            }

            return .approved(lock: existing)
        }

        if let rejection = checkSymbolCooldownAndHysteresis(
            symbol: symbol,
            timeframe: timeframe,
            direction: direction,
            qualityScore: qualityScore,
            nowServerEpoch: nowServerEpoch
        ) {
            return .rejected(reason: rejection)
        }

        let lock = CandleDirectionLock(
            key: key,
            direction: direction,
            lockedAtServerEpoch: nowServerEpoch,
            lockedPhase: phase,
            lockedQualityScore: qualityScore,
            hasEmittedConfirmedSignal: commitAsEmitted
        )
        candleLocks[key] = lock

        if commitAsEmitted {
            recordConfirmedSignal(
                symbol: symbol,
                timeframe: timeframe,
                candleOpenTime: candleOpenTime,
                direction: direction,
                qualityScore: qualityScore,
                nowServerEpoch: nowServerEpoch
            )
        }

        totalApprovedCount += 1
        pruneIfNeeded()
        return .approved(lock: lock)
    }

    public func evaluateAndLock(
        candidate: SignalCandidate,
        phase: SignalEvaluationPhase,
        nowServerEpoch: TimeInterval,
        commitAsEmitted: Bool
    ) -> StabilityDecision {
        evaluateAndLock(
            symbol: candidate.bucket.symbol,
            timeframe: candidate.bucket.signalTimeframe,
            candleOpenTime: candidate.candleOpenTime,
            direction: candidate.direction,
            phase: phase,
            qualityScore: candidate.setupQualityScore,
            nowServerEpoch: nowServerEpoch,
            commitAsEmitted: commitAsEmitted
        )
    }

    public func sealCandleAsAborted(
        symbol: String,
        timeframe: Timeframe,
        candleOpenTime: TimeInterval,
        originalDirection: TradeDirection,
        nowServerEpoch: TimeInterval
    ) {
        let key = CandleLockKey(symbol: symbol, timeframe: timeframe, candleOpenTime: candleOpenTime)
        let sealed = CandleDirectionLock(
            key: key,
            direction: originalDirection,
            lockedAtServerEpoch: nowServerEpoch,
            lockedPhase: .formingPreClose,
            lockedQualityScore: 0.0,
            hasEmittedConfirmedSignal: true
        )
        candleLocks[key] = sealed
        pruneIfNeeded()
    }

    public func lockedDirection(
        symbol: String,
        timeframe: Timeframe,
        candleOpenTime: TimeInterval
    ) -> TradeDirection? {
        candleLocks[CandleLockKey(symbol: symbol, timeframe: timeframe, candleOpenTime: candleOpenTime)]?.direction
    }

    public func hasEmittedForCandle(
        symbol: String,
        timeframe: Timeframe,
        candleOpenTime: TimeInterval
    ) -> Bool {
        candleLocks[CandleLockKey(symbol: symbol, timeframe: timeframe, candleOpenTime: candleOpenTime)]?.hasEmittedConfirmedSignal ?? false
    }

    public func reset(symbol: String? = nil) {
        if let symbol {
            candleLocks = candleLocks.filter { $0.key.symbol != symbol }
            lastConfirmedBySymbol.removeValue(forKey: symbol)
        } else {
            candleLocks.removeAll()
            lastConfirmedBySymbol.removeAll()
        }
    }

    public func snapshot() -> SignalStabilitySnapshot {
        SignalStabilitySnapshot(
            activeLockCount: candleLocks.count,
            totalApprovedCount: totalApprovedCount,
            totalFlipRejections: totalFlipRejections,
            totalCooldownRejections: totalCooldownRejections,
            totalHysteresisRejections: totalHysteresisRejections
        )
    }

    private func checkSymbolCooldownAndHysteresis(
        symbol: String,
        timeframe: Timeframe,
        direction: TradeDirection,
        qualityScore: Double,
        nowServerEpoch: TimeInterval
    ) -> StabilityRejectionReason? {
        if qualityScore < config.minimumBaselineQualityScore {
            totalHysteresisRejections += 1
            return .insufficientReversalHysteresis(
                requiredMargin: config.minimumBaselineQualityScore,
                actualScore: qualityScore
            )
        }

        guard let last = lastConfirmedBySymbol[symbol] else {
            return nil
        }

        let elapsed = max(0.0, nowServerEpoch - last.emittedAtServerEpoch)
        let tfScale = max(1.0, Double(timeframe.rawValue) / 60.0)

        if last.direction == direction {
            let requiredCooldown = min(config.sameDirectionCooldownSeconds * tfScale, Double(timeframe.rawValue) * 0.95)
            if elapsed < requiredCooldown {
                totalCooldownRejections += 1
                return .symbolCooldownActive(remainingSeconds: requiredCooldown - elapsed)
            }
        } else {
            let requiredOppositeCooldown = min(config.oppositeDirectionCooldownSeconds * tfScale, Double(timeframe.rawValue) * 1.95)
            if elapsed < requiredOppositeCooldown {
                totalCooldownRejections += 1
                return .symbolCooldownActive(remainingSeconds: requiredOppositeCooldown - elapsed)
            }

            let hysteresisWindow = requiredOppositeCooldown * 2.0
            if elapsed < hysteresisWindow {
                let requiredScore = min(1.0, last.qualityScore + config.reversalHysteresisMargin)
                if qualityScore < requiredScore {
                    totalHysteresisRejections += 1
                    return .insufficientReversalHysteresis(requiredMargin: requiredScore, actualScore: qualityScore)
                }
            }
        }

        return nil
    }

    private func recordConfirmedSignal(
        symbol: String,
        timeframe: Timeframe,
        candleOpenTime: TimeInterval,
        direction: TradeDirection,
        qualityScore: Double,
        nowServerEpoch: TimeInterval
    ) {
        lastConfirmedBySymbol[symbol] = LastSymbolSignal(
            direction: direction,
            timeframe: timeframe,
            candleOpenTime: candleOpenTime,
            emittedAtServerEpoch: nowServerEpoch,
            qualityScore: qualityScore
        )
    }

    private func pruneIfNeeded() {
        guard candleLocks.count > config.maxRetainedLocks else { return }
        let sortedKeys = candleLocks.sorted { $0.value.lockedAtServerEpoch < $1.value.lockedAtServerEpoch }
        let excess = candleLocks.count - config.maxRetainedLocks
        for (key, _) in sortedKeys.prefix(excess) {
            candleLocks.removeValue(forKey: key)
        }
    }
}
