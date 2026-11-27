import Foundation
import GRDB

/// Purged & Embargoed Cross-Symbol Walk-Forward Strategy Lab Engine.
/// - Uses lock-free GRDB snapshots (`makeSnapshotPool()`) so live ingestion never blocks.
/// - Enforces hard Insufficient Data gate (`< 200` pooled OOS trades OR missing `hasIntrabarCheckpoints` for `CURRENT_CANDLE`).
/// - Grades strictly on `effectiveExpiryHorizon` resolved against `verifiedExpirySlots`.
/// - Evaluates Tap-Lag x Payout Stress Matrix and Politis-Romano Stationary Block Bootstrap.
public actor WalkForwardEngine {
    public static let minPooledOOSTrades = 200
    public static let skippedReplayGates: [String] = [
        "ForexFactory news blackout",
        "Deriv/OANDA anomaly veto",
        "OTC crowd sentiment"
    ]

    private let marketPool: DatabasePool

    public init(marketPool: DatabasePool) {
        self.marketPool = marketPool
    }

    public func run(
        config: WalkForwardConfig,
        verifiedExpirySlots: Set<ExpiryHorizon>,
        thermalTier: ProcessInfo.ThermalState = .nominal
    ) throws -> WalkForwardOutcome {
        let effectiveHorizon = config.pooledKey.expiryHorizon.resolved(against: verifiedExpirySlots)
        let snapshotPool = try marketPool.makeSnapshotPool()

        var candlesBySymbol: [String: [ClosedCandle]] = [:]
        try snapshotPool.read { db in
            for sym in config.symbols {
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM candles WHERE symbol = ? AND timeframe_sec = ? ORDER BY open_time ASC",
                    arguments: [sym, config.signalTimeframe.rawValue]
                )
                candlesBySymbol[sym] = rows.map(MarketDataStore.rowToCandle)
            }
        }

        return evaluateLoadedCandles(
            candlesBySymbol: candlesBySymbol,
            config: config,
            effectiveHorizon: effectiveHorizon,
            verifiedExpirySlots: verifiedExpirySlots,
            thermalTier: thermalTier
        )
    }

    /// Pure deterministic replay entry point (also directly testable with synthetic datasets).
    public func evaluateLoadedCandles(
        candlesBySymbol: [String: [ClosedCandle]],
        config: WalkForwardConfig,
        effectiveHorizon: ExpiryHorizon,
        verifiedExpirySlots: Set<ExpiryHorizon>,
        thermalTier: ProcessInfo.ThermalState = .nominal
    ) -> WalkForwardOutcome {
        let horizonBars = max(1, effectiveHorizon.rawValue / config.signalTimeframe.rawValue)
        let purgeBars = max(1, effectiveHorizon.purgeBarsOnM1 / max(1, config.signalTimeframe.rawValue / 60))
        let embargoBars = max(purgeBars, effectiveHorizon.embargoBarsOnM1 / max(1, config.signalTimeframe.rawValue / 60))

        struct ReplayTrade {
            let fold: Int
            let direction: TradeDirection
            let entryPricesByLag: [Double: Double]
            let exitPrice: Double
            let payoutDecimal: Double
            let usedSyntheticPayout: Bool
        }

        var allOOSTrades: [ReplayTrade] = []
        var sawSyntheticPayout = false

        if config.pooledKey.entryMode == .currentCandle {
            let hasCheckpoints = candlesBySymbol.values.flatMap { $0 }.contains { $0.hasIntrabarCheckpoints }
            if !hasCheckpoints {
                return .insufficientData(
                    reason: "Missing live intrabar checkpoints (t+0..2s) required for CURRENT_CANDLE replay.",
                    oosTradeCount: 0
                )
            }
        }

        for (_, candles) in candlesBySymbol.sorted(by: { $0.key < $1.key }) {
            guard candles.count >= 240 else { continue }
            let foldCount = max(2, config.folds)
            let usableStart = 200
            let usableLen = candles.count - usableStart - horizonBars - 1
            guard usableLen >= foldCount * 10 else { continue }
            let foldSize = usableLen / foldCount

            for fold in 0..<foldCount {
                let testStart = usableStart + fold * foldSize + purgeBars
                let testEnd = min(candles.count - horizonBars - 1, usableStart + (fold + 1) * foldSize - embargoBars)
                guard testEnd > testStart else { continue }

                for idx in testStart..<testEnd {
                    let window = Array(candles[max(0, idx - 219)...idx])
                    let regime = RegimeClassifier.evaluate(
                        candles: window,
                        timeframe: config.signalTimeframe,
                        marketKind: config.pooledKey.marketKind
                    )
                    guard !regime.isPinRiskBlocked, regime.regime != .chopOrRandomWalk else { continue }

                    let setup: RawStrategySetup?
                    if config.pooledKey.marketKind == .live {
                        setup = LiveStrategyEngine.evaluate(
                            candles: window,
                            higherTFCandles: nil,
                            timeframe: config.signalTimeframe,
                            regime: regime,
                            verifiedExpirySlots: verifiedExpirySlots
                        )
                    } else {
                        let dummyToxic = ToxicRadarReading(
                            symbol: candles[idx].symbol,
                            score: 15.0,
                            l5rRate: 0.05,
                            wickBodyRatio: 0.2,
                            chop14: regime.chop14,
                            tickJitterCV: 0.1,
                            payoutCompressionOverrideActive: false
                        )
                        let dummyCrowd = CrowdTrapReading(
                            symbol: candles[idx].symbol,
                            safeSkewThreshold: 0.1,
                            crowdCallRatio: nil,
                            isSentimentVetoedForCall: false,
                            isSentimentVetoedForPut: false,
                            isRoundNumberPinRisk: false
                        )
                        setup = OTCStrategyEngine.evaluate(
                            candles: window,
                            higherTFCandles: nil,
                            timeframe: config.signalTimeframe,
                            regime: regime,
                            toxicReading: dummyToxic,
                            crowdTrap: dummyCrowd,
                            verifiedExpirySlots: verifiedExpirySlots
                        )
                    }

                    guard let matched = setup, matched.strategyID == config.pooledKey.strategyID else { continue }

                    let entryBar = candles[idx + 1]
                    let exitBar = candles[idx + horizonBars]
                    let payoutPct = candles[idx].payoutPct ?? (config.pooledKey.marketKind == .otc ? 85.0 : 82.0)
                    let isSynth = (candles[idx].payoutSource == .syntheticFallback) || (candles[idx].payoutPct == nil)
                    if isSynth { sawSyntheticPayout = true }

                    var lagPrices: [Double: Double] = [:]
                    lagPrices[0.0] = entryBar.priceAtT0 ?? entryBar.open
                    lagPrices[0.5] = entryBar.priceAtT05 ?? entryBar.open
                    lagPrices[1.0] = entryBar.priceAtT10 ?? entryBar.open
                    lagPrices[2.0] = entryBar.priceAtT20 ?? entryBar.open

                    allOOSTrades.append(ReplayTrade(
                        fold: fold,
                        direction: matched.direction,
                        entryPricesByLag: lagPrices,
                        exitPrice: exitBar.close,
                        payoutDecimal: payoutPct / 100.0,
                        usedSyntheticPayout: isSynth
                    ))
                }
            }
        }

        guard allOOSTrades.count >= Self.minPooledOOSTrades else {
            return .insufficientData(
                reason: "Pooled OOS trades (\(allOOSTrades.count)) below required minimum of \(Self.minPooledOOSTrades).",
                oosTradeCount: allOOSTrades.count
            )
        }

        // Compute Tap-Lag EV stress matrix
        var evByTapLag: [Double: Double] = [:]
        for lag in config.tapLagSeconds {
            var evSum = 0.0
            for t in allOOSTrades {
                let entry = t.entryPricesByLag[lag] ?? t.entryPricesByLag[0.0] ?? 0.0
                if abs(t.exitPrice - entry) < 1e-12 { continue }
                let won = (t.direction == .call) ? (t.exitPrice > entry) : (t.exitPrice < entry)
                evSum += won ? t.payoutDecimal : -1.0
            }
            evByTapLag[lag] = evSum / Double(allOOSTrades.count)
        }

        // Compute Payout Tier stress matrix at 1.0s lag
        var evByPayoutTier: [Double: Double] = [:]
        var winsAt1s = 0
        var tradeReturnsAt1s: [Double] = []
        tradeReturnsAt1s.reserveCapacity(allOOSTrades.count)

        for t in allOOSTrades {
            let entry = t.entryPricesByLag[1.0] ?? t.entryPricesByLag[0.0] ?? 0.0
            let won = (t.direction == .call) ? (t.exitPrice > entry) : (t.exitPrice < entry)
            if won { winsAt1s += 1 }
            // Fixed 2% stake return per trade for Stationary Block Bootstrap
            tradeReturnsAt1s.append(won ? (0.02 * t.payoutDecimal) : -0.02)
        }
        let oosWinRate = Double(winsAt1s) / Double(allOOSTrades.count)
        let (wilsonLow, _) = StatisticalCalibration.wilson95Interval(wins: winsAt1s, total: allOOSTrades.count)

        for tier in config.payoutTiers {
            evByPayoutTier[tier] = oosWinRate * tier - (1.0 - oosWinRate)
        }

        // Fold stability
        let groupedFolds = Dictionary(grouping: allOOSTrades, by: \.fold)
        var positiveFolds = 0
        for (_, foldTrades) in groupedFolds {
            let ev = foldTrades.reduce(0.0) { acc, t in
                let entry = t.entryPricesByLag[1.0] ?? t.entryPricesByLag[0.0] ?? 0.0
                let won = (t.direction == .call) ? (t.exitPrice > entry) : (t.exitPrice < entry)
                return acc + (won ? t.payoutDecimal : -1.0)
            }
            if ev > 0 { positiveFolds += 1 }
        }
        let positiveFoldRatio = groupedFolds.isEmpty ? 0.0 : Double(positiveFolds) / Double(groupedFolds.count)

        // Thermal-aware Stationary Block Bootstrap (2,500 on .fair, 10,000 on .nominal)
        let effectivePaths = (thermalTier == .fair) ? min(config.bootstrapPaths, 2_500) : config.bootstrapPaths
        let bootstrap = BlockBootstrapSimulator.simulate(
            tradeReturns: tradeReturnsAt1s,
            paths: effectivePaths,
            tradesPerPath: 250,
            meanBlockLength: config.meanBlockLength
        )

        // Promotion gate check
        let requiredEV: Double
        let benchmarkEV: Double
        if effectiveHorizon == .s60 {
            requiredEV = 0.025
            benchmarkEV = evByTapLag[1.0] ?? -1.0
        } else if effectiveHorizon.rawValue <= 300 {
            requiredEV = 0.020
            benchmarkEV = evByTapLag[1.0] ?? -1.0
        } else {
            requiredEV = 0.020
            benchmarkEV = evByTapLag[2.0] ?? evByTapLag[1.0] ?? -1.0
        }

        let passesGate = (allOOSTrades.count >= Self.minPooledOOSTrades)
            && (benchmarkEV >= requiredEV)
            && (bootstrap.p95MDD <= 0.25)

        return .completed(WalkForwardReport(
            pooledKey: config.pooledKey,
            effectiveExpiryHorizon: effectiveHorizon,
            oosTradeCount: allOOSTrades.count,
            oosWinRate: oosWinRate,
            wilsonLower95: wilsonLow,
            usedSyntheticPayouts: sawSyntheticPayout,
            skippedGatesNotice: Self.skippedReplayGates,
            evByTapLag: evByTapLag,
            evByPayoutTier: evByPayoutTier,
            positiveFoldRatio: positiveFoldRatio,
            bootstrapP50MDD: bootstrap.p50MDD,
            bootstrapP95MDD: bootstrap.p95MDD,
            bootstrapP99MDD: bootstrap.p99MDD,
            bootstrapP99LossStreak: bootstrap.p99MaxLossStreak,
            probabilityDD20Pct: bootstrap.probabilityDD20Pct,
            passesDemoPromotionGate: passesGate
        ))
    }
}
