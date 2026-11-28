import Foundation

public actor ArmingStateMachine {
    public static let antiFlipAbortReason = "Direction invalidated — anti-flip lock"

    private struct CandleKey: Hashable {
        let symbol: String
        let timeframe: Timeframe
        let candleOpenTime: TimeInterval
    }

    private var state: ArmingState = .scanning
    private var armingCapturedPrice: Double?
    private var armingCandleOpenTime: TimeInterval?
    private var armingDirection: TradeDirection?
    private var armingSymbol: String?
    private var armingTimeframe: Timeframe?
    private var lockedDirectionByCandle: [CandleKey: TradeDirection] = [:]
    private var invalidatedCandles: Set<CandleKey> = []

    public init() {}

    public func currentState() -> ArmingState { state }
    public func currentArmingDirection() -> TradeDirection? { armingDirection }
    public func currentArmingCandleOpenTime() -> TimeInterval? { armingCandleOpenTime }

    public func setDisciplineTelemetryOnly(reason: String) {
        if case .confirmed = state { return }
        clearArmingContext()
        state = .disciplineTelemetryOnly(reason: reason)
    }

    public func evaluatePreCloseArming(
        candidate: SignalCandidate,
        secondsToClose: Int,
        currentPrice: Double,
        zScore: Double,
        zConfirmThreshold: Double
    ) -> ArmingState {
        if case .confirmed = state { return state }

        let key = CandleKey(
            symbol: candidate.bucket.symbol,
            timeframe: candidate.bucket.signalTimeframe,
            candleOpenTime: candidate.candleOpenTime
        )

        if invalidatedCandles.contains(key) { return state }

        if let lockedDir = lockedDirectionByCandle[key], lockedDir != candidate.direction {
            invalidatedCandles.insert(key)
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
            return state
        }

        if case .arming(let existing, _) = state {
            let isSameCandle =
                armingSymbol == candidate.bucket.symbol &&
                armingTimeframe == candidate.bucket.signalTimeframe &&
                armingCandleOpenTime == candidate.candleOpenTime

            if isSameCandle {
                if let lockedDir = armingDirection, lockedDir != candidate.direction {
                    invalidatedCandles.insert(key)
                    clearArmingContext()
                    state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
                    return state
                }
                state = .arming(candidate: existing, secondsToClose: max(0, secondsToClose))
                return state
            } else {
                clearArmingContext()
            }
        } else if armingCandleOpenTime != nil && armingCandleOpenTime != candidate.candleOpenTime {
            clearArmingContext()
        }

        let tf = candidate.bucket.signalTimeframe
        switch tf {
        case .m1:
            if secondsToClose <= 2 {
                return state
            } else if secondsToClose <= 3 && zScore >= (zConfirmThreshold + 0.10) {
                beginArming(candidate: candidate, key: key, secondsToClose: secondsToClose, currentPrice: currentPrice)
            } else if secondsToClose <= 5 && zScore >= zConfirmThreshold {
                beginArming(candidate: candidate, key: key, secondsToClose: secondsToClose, currentPrice: currentPrice)
            }
        case .m5, .m30, .h1:
            if secondsToClose <= 10 && secondsToClose > 0 {
                beginArming(candidate: candidate, key: key, secondsToClose: secondsToClose, currentPrice: currentPrice)
            }
        }
        return state
    }

    public func confirmNextCandle(
        candidate: SignalCandidate,
        currentPrice: Double,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        if case .confirmed = state { return state }

        let key = CandleKey(
            symbol: candidate.bucket.symbol,
            timeframe: candidate.bucket.signalTimeframe,
            candleOpenTime: candidate.candleOpenTime
        )

        if invalidatedCandles.contains(key) {
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
            return state
        }

        if let lockedDir = lockedDirectionByCandle[key], lockedDir != candidate.direction {
            invalidatedCandles.insert(key)
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
            return state
        }

        let isMatchingArmedCandle =
            armingSymbol == candidate.bucket.symbol &&
            armingTimeframe == candidate.bucket.signalTimeframe &&
            armingCandleOpenTime == candidate.candleOpenTime

        if isMatchingArmedCandle, let armedDir = armingDirection, armedDir != candidate.direction {
            invalidatedCandles.insert(key)
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
            return state
        }

        let matchedArmPrice: Double? = isMatchingArmedCandle ? armingCapturedPrice : nil
        let armPrice = matchedArmPrice ?? candidate.armReferencePrice ?? candidate.entryReferencePrice
        let sigma = candidate.regime.ewmaVolatility
        let maxSlip = 0.35 * sigma * armPrice

        if sigma > 0 && abs(currentPrice - armPrice) > maxSlip {
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: "Missed Entry — Skipped")
            return state
        }

        lockedDirectionByCandle[key] = candidate.direction
        pruneLockHistoryIfNeeded()

        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        clearArmingContext()
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    public func confirmCurrentCandle(
        candidate: SignalCandidate,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        if case .confirmed = state { return state }
        guard candidate.entryMode == .currentCandle, candidate.bucket.signalTimeframe != .m1 else {
            return state
        }

        let key = CandleKey(
            symbol: candidate.bucket.symbol,
            timeframe: candidate.bucket.signalTimeframe,
            candleOpenTime: candidate.candleOpenTime
        )

        if invalidatedCandles.contains(key) {
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
            return state
        }

        if let lockedDir = lockedDirectionByCandle[key], lockedDir != candidate.direction {
            invalidatedCandles.insert(key)
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: Self.antiFlipAbortReason)
            return state
        }

        lockedDirectionByCandle[key] = candidate.direction
        pruneLockHistoryIfNeeded()

        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        clearArmingContext()
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    public func handlePairChanged(newActiveSymbol: String) -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            if candidate.bucket.symbol != newActiveSymbol {
                clearArmingContext()
                state = .aborted(symbol: candidate.bucket.symbol, reason: "pair changed")
            }
        case .confirmed:
            break
        default:
            break
        }
        return state
    }

    public func handleSettingsChanged() -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            clearArmingContext()
            state = .aborted(symbol: candidate.bucket.symbol, reason: "settings changed")
        case .confirmed:
            break
        default:
            break
        }
        return state
    }

    public func handleTickStall(symbol: String) -> ArmingState {
        if case .arming(let candidate, _) = state, candidate.bucket.symbol == symbol {
            clearArmingContext()
            state = .aborted(symbol: symbol, reason: "feed stalled")
        }
        return state
    }

    public func expireWindowIfNeeded(nowServerEpoch: TimeInterval) -> ArmingState {
        if case .confirmed(_, let endsAt) = state, nowServerEpoch >= endsAt {
            clearArmingContext()
            state = .scanning
        } else if case .aborted = state {
            clearArmingContext()
            state = .scanning
        }
        return state
    }

    public static func executionWindowSeconds(for timeframe: Timeframe) -> TimeInterval {
        switch timeframe {
        case .m1: return 3.0
        case .m5: return 10.0
        case .m30, .h1: return 30.0
        }
    }

    private func beginArming(
        candidate: SignalCandidate,
        key: CandleKey,
        secondsToClose: Int,
        currentPrice: Double
    ) {
        armingCapturedPrice = currentPrice
        armingCandleOpenTime = candidate.candleOpenTime
        armingDirection = candidate.direction
        armingSymbol = candidate.bucket.symbol
        armingTimeframe = candidate.bucket.signalTimeframe
        lockedDirectionByCandle[key] = candidate.direction
        pruneLockHistoryIfNeeded()
        state = .arming(candidate: candidate, secondsToClose: max(0, secondsToClose))
    }

    private func clearArmingContext() {
        armingCapturedPrice = nil
        armingCandleOpenTime = nil
        armingDirection = nil
        armingSymbol = nil
        armingTimeframe = nil
    }

    private func pruneLockHistoryIfNeeded() {
        let maxEntries = 128
        if lockedDirectionByCandle.count > maxEntries {
            let sorted = lockedDirectionByCandle.keys.sorted { $0.candleOpenTime < $1.candleOpenTime }
            for k in sorted.prefix(lockedDirectionByCandle.count - maxEntries) {
                lockedDirectionByCandle.removeValue(forKey: k)
                invalidatedCandles.remove(k)
            }
        }
    }
}
