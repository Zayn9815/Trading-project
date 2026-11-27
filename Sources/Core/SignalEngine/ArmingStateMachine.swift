import Foundation

/// Arming State Machine & Late-Tick Slippage Cancel Guard:
/// - `NEXT_CANDLE`: `scanning -> arming` (captures `armReferencePrice`) `-> confirmed` (`candleClose + 150ms`)
///   or `aborted(symbol, reason: "Missed Entry — Skipped")` if `abs(currentPrice - armPrice) > 0.35 * sigma_ewma * armPrice`.
/// - Mid-ARMING pair change -> `aborted(symbol, reason: "pair changed")`.
/// - Mid-ARMING settings change -> `aborted(symbol, reason: "settings changed")`.
/// - Active `CONFIRMED` execution window is strictly immutable until expiry.
public actor ArmingStateMachine {
    private var state: ArmingState = .scanning
    private var armingCapturedPrice: Double?

    public init() {}

    public func currentState() -> ArmingState {
        state
    }

    public func setDisciplineTelemetryOnly(reason: String) {
        if case .confirmed = state { return }
        state = .disciplineTelemetryOnly(reason: reason)
        armingCapturedPrice = nil
    }

    /// Evaluates whether a `NEXT_CANDLE` candidate can enter `ARMING` before candle close.
    /// - 1m: at `T-5s` with `z >= zConfirm` or `T-3s` with `z >= zConfirm + 0.10`; suppresses unarmed final-2s spikes.
    /// - 5m/30m/1h: at `T-10s`.
    public func evaluatePreCloseArming(
        candidate: SignalCandidate,
        secondsToClose: Int,
        currentPrice: Double,
        zScore: Double,
        zConfirmThreshold: Double
    ) -> ArmingState {
        if case .confirmed = state { return state }

        let tf = candidate.bucket.signalTimeframe
        switch tf {
        case .m1:
            if secondsToClose <= 2 {
                // Suppress unarmed final-2s spikes
                if case .arming(let existing, _) = state, existing.bucket.symbol == candidate.bucket.symbol {
                    state = .arming(candidate: existing, secondsToClose: max(0, secondsToClose))
                }
                return state
            } else if secondsToClose <= 3 && zScore >= (zConfirmThreshold + 0.10) {
                armingCapturedPrice = armingCapturedPrice ?? currentPrice
                state = .arming(candidate: candidate, secondsToClose: secondsToClose)
            } else if secondsToClose <= 5 && zScore >= zConfirmThreshold {
                armingCapturedPrice = armingCapturedPrice ?? currentPrice
                state = .arming(candidate: candidate, secondsToClose: secondsToClose)
            }
        case .m5, .m30, .h1:
            if secondsToClose <= 10 && secondsToClose > 0 {
                armingCapturedPrice = armingCapturedPrice ?? currentPrice
                state = .arming(candidate: candidate, secondsToClose: secondsToClose)
            }
        }
        return state
    }

    /// Confirms a `NEXT_CANDLE` signal at `candleClose + 150ms`, enforcing the Late-Tick Slippage Cancel Guard.
    public func confirmNextCandle(
        candidate: SignalCandidate,
        currentPrice: Double,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        if case .confirmed = state { return state }

        let armPrice = armingCapturedPrice ?? candidate.armReferencePrice ?? candidate.entryReferencePrice
        let sigma = candidate.regime.ewmaVolatility
        let maxSlip = 0.35 * sigma * armPrice

        if sigma > 0 && abs(currentPrice - armPrice) > maxSlip {
            armingCapturedPrice = nil
            state = .aborted(symbol: candidate.bucket.symbol, reason: "Missed Entry — Skipped")
            return state
        }

        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        armingCapturedPrice = nil
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    /// Confirms an experimental `CURRENT_CANDLE` signal directly (skips arming; debounce already enforced in `IntrabarEvaluator`).
    public func confirmCurrentCandle(
        candidate: SignalCandidate,
        nowServerEpoch: TimeInterval
    ) -> ArmingState {
        if case .confirmed = state { return state }
        guard candidate.entryMode == .currentCandle, candidate.bucket.signalTimeframe != .m1 else {
            return state
        }
        let windowSec = Self.executionWindowSeconds(for: candidate.bucket.signalTimeframe)
        armingCapturedPrice = nil
        state = .confirmed(signal: candidate, executionWindowEndsAt: nowServerEpoch + windowSec)
        return state
    }

    public func handlePairChanged(newActiveSymbol: String) -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            if candidate.bucket.symbol != newActiveSymbol {
                armingCapturedPrice = nil
                state = .aborted(symbol: candidate.bucket.symbol, reason: "pair changed")
            }
        case .confirmed:
            // Active CONFIRMED window is immutable
            break
        default:
            break
        }
        return state
    }

    public func handleSettingsChanged() -> ArmingState {
        switch state {
        case .arming(let candidate, _):
            armingCapturedPrice = nil
            state = .aborted(symbol: candidate.bucket.symbol, reason: "settings changed")
        case .confirmed:
            // Active CONFIRMED window is immutable
            break
        default:
            break
        }
        return state
    }

    public func handleTickStall(symbol: String) -> ArmingState {
        if case .arming(let candidate, _) = state, candidate.bucket.symbol == symbol {
            armingCapturedPrice = nil
            state = .aborted(symbol: symbol, reason: "feed stalled")
        }
        return state
    }

    public func expireWindowIfNeeded(nowServerEpoch: TimeInterval) -> ArmingState {
        if case .confirmed(_, let endsAt) = state, nowServerEpoch >= endsAt {
            state = .scanning
        } else if case .aborted = state {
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
}
