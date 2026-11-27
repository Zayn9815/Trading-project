import Foundation

/// 5-state Anti-Tilt Session Risk Guard:
/// - Quarter-Kelly stake cap `min(0.25 * max(0.0, p - (1.0 - p) / b), 0.02)` (0% if `p <= p_BE`)
/// - `cautionHalfSize`: 2 consecutive losses OR -2.5% DD OR `.riskGuardBlind` -> half stake & +4.0% EV floor
/// - `cooldownLocked`: 3 consecutive losses OR passive stake > 1.35x after loss (anti-Martingale) -> 45 min mute
/// - `dailyStopLocked`: -5.0% PnL OR 10 trades -> 00:00 UTC
/// - `dailyProfitLocked`: +6.0% PnL OR 40% giveback from >= +4.0% peak -> 00:00 UTC
public actor SessionRiskGuard<Store: LedgerStoring>: SessionRiskGuarding {
    private let ledger: Store
    private var activeAnchor: LockoutAnchor?
    private var cachedStartingEquity: Double = 1000.0
    private var cachedCurrentEquity: Double = 1000.0
    private var cachedPeakEquity: Double = 1000.0
    private var cachedTradesToday: Int = 0
    private var cachedConsecLosses: Int = 0
    private var cachedLastLossStake: Double?
    private let bootTimeProvider: @Sendable () -> Int64
    private let monotonicProvider: @Sendable () -> Double

    public init(
        ledger: Store,
        bootTimeProvider: @escaping @Sendable () -> Int64 = LockoutAnchorEvaluator.currentBootTimeSeconds,
        monotonicProvider: @escaping @Sendable () -> Double = ServerClockSync.currentMonotonicSeconds
    ) {
        self.ledger = ledger
        self.bootTimeProvider = bootTimeProvider
        self.monotonicProvider = monotonicProvider
    }

    public func hydrateFromLedger(utcDay: String = LedgerStore<RealMode>.utcDayString(for: Date())) async throws {
        let summary = try await ledger.loadDailyEquitySummary(for: utcDay)
        cachedStartingEquity = max(summary.startingEquity, 1.0)
        cachedCurrentEquity = summary.currentEquity
        cachedPeakEquity = max(summary.peakEquity, cachedStartingEquity)
        cachedTradesToday = summary.tradesToday
        cachedConsecLosses = summary.consecutiveLosses
        cachedLastLossStake = summary.lastLossStake
        activeAnchor = try await ledger.loadLockoutAnchor()
    }

    public static func quarterKellyFraction(winProb p: Double, payoutDecimal b: Double) -> Double {
        let payout = max(b, 0.01)
        let pBE = 1.0 / (1.0 + payout)
        guard p.isFinite, p > pBE else { return 0.0 }
        let fullKelly = p - (1.0 - p) / payout
        return min(max(0.25 * fullKelly, 0.0), 0.02)
    }

    public func currentState(nowServerEpoch: TimeInterval?, healthState: TelemetryHealthState) -> SessionRiskState {
        if let anchor = activeAnchor {
            let locked = LockoutAnchorEvaluator.isLockoutActive(
                anchor,
                nowServerEpoch: nowServerEpoch,
                currentBootTimeSec: bootTimeProvider(),
                currentMonotonicSec: monotonicProvider()
            )
            if locked {
                switch anchor.reason {
                case .consecutiveLosses, .antiMartingaleTiltBreaker:
                    return .cooldownLocked(anchor: anchor)
                case .dailyStopLoss, .dailyMaxTrades:
                    return .dailyStopLocked(anchor: anchor)
                case .dailyProfitTarget, .profitGivebackGuard:
                    return .dailyProfitLocked(anchor: anchor)
                }
            } else {
                activeAnchor = nil
            }
        }

        let ddPct = (cachedCurrentEquity - cachedStartingEquity) / max(cachedStartingEquity, 1.0)
        if case .riskGuardBlind = healthState {
            return .cautionHalfSize(recommendedStakeFraction: 0.01, minEVRequired: 0.04)
        }
        if cachedConsecLosses >= 2 || ddPct <= -0.025 {
            return .cautionHalfSize(recommendedStakeFraction: 0.01, minEVRequired: 0.04)
        }
        return .active(recommendedStakeFraction: 0.02)
    }

    public func evaluateStakeGuidance(
        winProb: Double,
        payoutDecimal: Double,
        nowServerEpoch: TimeInterval?,
        healthState: TelemetryHealthState
    ) -> SessionRiskState {
        let base = currentState(nowServerEpoch: nowServerEpoch, healthState: healthState)
        let qKelly = Self.quarterKellyFraction(winProb: winProb, payoutDecimal: payoutDecimal)
        switch base {
        case .active:
            return .active(recommendedStakeFraction: qKelly)
        case .cautionHalfSize(_, let minEV):
            return .cautionHalfSize(recommendedStakeFraction: qKelly * 0.5, minEVRequired: minEV)
        default:
            return base
        }
    }

    public func onPassiveOrderOpened(stake: Double, equity: Double, nowServerEpoch: TimeInterval?) throws -> SessionRiskState {
        if cachedStartingEquity <= 0 && equity > 0 {
            cachedStartingEquity = equity
            cachedCurrentEquity = equity
            cachedPeakEquity = equity
        }

        // Anti-Martingale Tilt Circuit Breaker: stake > 1.35x immediately after a loss
        if let prevLossStake = cachedLastLossStake, prevLossStake > 0, stake > (prevLossStake * 1.35) {
            let anchor = LockoutAnchorEvaluator.createAnchor(
                durationSeconds: 45.0 * 60.0,
                nowServerEpoch: nowServerEpoch,
                reason: .antiMartingaleTiltBreaker,
                bootTimeSec: bootTimeProvider(),
                monotonicSec: monotonicProvider()
            )
            activeAnchor = anchor
            Task { try? await ledger.saveLockoutAnchor(anchor) }
            return .cooldownLocked(anchor: anchor)
        }

        return currentState(nowServerEpoch: nowServerEpoch, healthState: .healthy)
    }

    public func onPassiveOrderClosed(profit: Double, isWin: Bool, equity: Double, nowServerEpoch: TimeInterval?) throws -> SessionRiskState {
        if equity > 0 {
            cachedCurrentEquity = equity
        } else {
            cachedCurrentEquity += profit
        }
        cachedPeakEquity = max(cachedPeakEquity, cachedCurrentEquity)
        cachedTradesToday += 1
        if isWin {
            cachedConsecLosses = 0
            cachedLastLossStake = nil
        } else {
            cachedConsecLosses += 1
            if profit < 0 { cachedLastLossStake = abs(profit) }
        }

        let start = max(cachedStartingEquity, 1.0)
        let pnlPct = (cachedCurrentEquity - start) / start
        let peakPct = (cachedPeakEquity - start) / start
        let secondsToMidnightUTC = Self.secondsUntilNextMidnightUTC(from: nowServerEpoch ?? Date().timeIntervalSince1970)

        var newAnchor: LockoutAnchor?
        if pnlPct <= -0.05 {
            newAnchor = LockoutAnchorEvaluator.createAnchor(
                durationSeconds: secondsToMidnightUTC,
                nowServerEpoch: nowServerEpoch,
                reason: .dailyStopLoss,
                bootTimeSec: bootTimeProvider(),
                monotonicSec: monotonicProvider()
            )
        } else if cachedTradesToday >= 10 {
            newAnchor = LockoutAnchorEvaluator.createAnchor(
                durationSeconds: secondsToMidnightUTC,
                nowServerEpoch: nowServerEpoch,
                reason: .dailyMaxTrades,
                bootTimeSec: bootTimeProvider(),
                monotonicSec: monotonicProvider()
            )
        } else if pnlPct >= 0.06 {
            newAnchor = LockoutAnchorEvaluator.createAnchor(
                durationSeconds: secondsToMidnightUTC,
                nowServerEpoch: nowServerEpoch,
                reason: .dailyProfitTarget,
                bootTimeSec: bootTimeProvider(),
                monotonicSec: monotonicProvider()
            )
        } else if peakPct >= 0.04 && (peakPct - pnlPct) >= (0.40 * peakPct) {
            newAnchor = LockoutAnchorEvaluator.createAnchor(
                durationSeconds: secondsToMidnightUTC,
                nowServerEpoch: nowServerEpoch,
                reason: .profitGivebackGuard,
                bootTimeSec: bootTimeProvider(),
                monotonicSec: monotonicProvider()
            )
        } else if cachedConsecLosses >= 3 {
            newAnchor = LockoutAnchorEvaluator.createAnchor(
                durationSeconds: 45.0 * 60.0,
                nowServerEpoch: nowServerEpoch,
                reason: .consecutiveLosses,
                bootTimeSec: bootTimeProvider(),
                monotonicSec: monotonicProvider()
            )
        }

        if let anchor = newAnchor {
            activeAnchor = anchor
            Task { try? await ledger.saveLockoutAnchor(anchor) }
        }

        return currentState(nowServerEpoch: nowServerEpoch, healthState: .healthy)
    }

    private static func secondsUntilNextMidnightUTC(from epoch: TimeInterval) -> TimeInterval {
        let day: TimeInterval = 86_400.0
        let nextMidnight = (floor(epoch / day) + 1.0) * day
        return max(60.0, nextMidnight - epoch)
    }
}
