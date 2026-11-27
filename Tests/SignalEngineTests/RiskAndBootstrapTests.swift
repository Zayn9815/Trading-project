import XCTest
@testable import KryosSignal

final class RiskAndBootstrapTests: XCTestCase {

    private func makeTempBootstrap() throws -> DatabaseBootstrap {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kryos_risk_\(UUID().uuidString)", isDirectory: true)
        return try DatabaseBootstrap(baseDirectory: dir)
    }

    func testAntiMartingaleCircuitBreakerAndTripleAnchorLockout() async throws {
        let db = try makeTempBootstrap()
        let ledger = LedgerStore<RealMode>(pool: db.realLedgerPool)
        let fixedBoot: Int64 = 1_699_000_000
        let guardActor = SessionRiskGuard(
            ledger: ledger,
            bootTimeProvider: { fixedBoot },
            monotonicProvider: { 500.0 }
        )

        // Record a $10 loss
        _ = try await guardActor.onPassiveOrderClosed(profit: -10.0, isWin: false, equity: 990.0, nowServerEpoch: 1_700_000_000)

        // Placing $15 (> 1.35x of $10) immediately trips anti-Martingale tilt breaker
        let state = try await guardActor.onPassiveOrderOpened(stake: 15.0, equity: 990.0, nowServerEpoch: 1_700_000_060)
        if case .cooldownLocked(let anchor) = state {
            XCTAssertEqual(anchor.reason, .antiMartingaleTiltBreaker)
            // Tampering wall clock does NOT bypass same-boot monotonic check
            XCTAssertTrue(LockoutAnchorEvaluator.isLockoutActive(anchor, nowServerEpoch: 1_700_999_999, currentBootTimeSec: fixedBoot, currentMonotonicSec: 600.0))
            // Post-reboot offline (nowServerEpoch == nil) fails closed
            XCTAssertTrue(LockoutAnchorEvaluator.isLockoutActive(anchor, nowServerEpoch: nil, currentBootTimeSec: fixedBoot + 1000, currentMonotonicSec: 99_999.0))
            // Post-reboot with verified server time past unlock releases lock
            XCTAssertFalse(LockoutAnchorEvaluator.isLockoutActive(anchor, nowServerEpoch: anchor.unlockServerEpoch + 10.0, currentBootTimeSec: fixedBoot + 1000, currentMonotonicSec: 50.0))
        } else {
            XCTFail("Expected cooldownLocked on anti-Martingale violation")
        }
    }

    func testPurgedWalkForwardInsufficientDataAndBlockBootstrapBounds() async throws {
        let db = try makeTempBootstrap()
        let wf = WalkForwardEngine(marketPool: db.marketPool)

        // Empty dataset -> Insufficient Data hard gate
        let cfg = WalkForwardConfig(
            pooledKey: PooledStrategyKey(strategyID: .otcExhaustion1m5m, marketKind: .otc, expiryHorizon: .s300, entryMode: .nextCandle),
            symbols: ["EURUSD_otc"],
            signalTimeframe: .m1
        )
        let outcome = try await wf.run(config: cfg, verifiedExpirySlots: ExpiryHorizon.baselineVerifiedSlots)
        if case .insufficientData(_, let count) = outcome {
            XCTAssertEqual(count, 0)
        } else {
            XCTFail("Expected insufficientData when OOS trades < 200")
        }

        // Missing intrabar checkpoints for CURRENT_CANDLE -> Insufficient Data
        let curCfg = WalkForwardConfig(
            pooledKey: PooledStrategyKey(strategyID: .otcExhaustion1m5m, marketKind: .otc, expiryHorizon: .s300, entryMode: .currentCandle),
            symbols: ["EURUSD_otc"],
            signalTimeframe: .m5
        )
        let curOutcome = await wf.evaluateLoadedCandles(
            candlesBySymbol: [:],
            config: curCfg,
            effectiveHorizon: .s300,
            verifiedExpirySlots: ExpiryHorizon.baselineVerifiedSlots
        )
        if case .insufficientData = curOutcome {} else {
            XCTFail("Expected insufficientData for CURRENT_CANDLE without intrabar checkpoints")
        }

        // Politis-Romano Stationary Block Bootstrap drawdown bounds
        let returns = (0..<200).map { ($0 % 3 == 0) ? -0.02 : (0.02 * 0.85) }
        let boot = BlockBootstrapSimulator.simulate(tradeReturns: returns, paths: 2_000, tradesPerPath: 250, meanBlockLength: 8.0, seed: 42)
        XCTAssertGreaterThanOrEqual(boot.p95MDD, boot.p50MDD)
        XCTAssertGreaterThanOrEqual(boot.p99MDD, boot.p95MDD)
        XCTAssertGreaterThan(boot.p99MaxLossStreak, 0)
        XCTAssertGreaterThanOrEqual(boot.probabilityDD20Pct, 0.0)
        XCTAssertLessThanOrEqual(boot.probabilityDD20Pct, 1.0)
    }

    // MARK: - v1.4 Upgrades Verification
    func testExecutionLagProfilerAndReflexDriftAdvisory() async {
        let profiler = ExecutionLagProfiler()
        // Establish baseline around 700ms across first 3 trades
        for i in 0..<3 {
            let t = TimeInterval(1000 + i * 100)
            await profiler.noteConfirmedSignal(symbol: "EURUSD_otc", direction: .call, confirmedServerTime: t, entryReferencePrice: 1.1000)
            let sample = await profiler.recordPassiveOrderOpened(orderID: "o\(i)", symbol: "EURUSD_otc", direction: .call, orderOpenTime: t + 0.70, orderEntryPrice: 1.1001)
            XCTAssertNotNil(sample)
            XCTAssertEqual(sample?.personalTapLagMs ?? 0, 700.0, accuracy: 1.0)
        }

        // Next 5 trades drift to 1400ms (+700ms > +400ms threshold)
        for i in 3..<8 {
            let t = TimeInterval(1000 + i * 100)
            await profiler.noteConfirmedSignal(symbol: "EURUSD_otc", direction: .call, confirmedServerTime: t, entryReferencePrice: 1.1000)
            _ = await profiler.recordPassiveOrderOpened(orderID: "o\(i)", symbol: "EURUSD_otc", direction: .call, orderOpenTime: t + 1.40, orderEntryPrice: 1.1002)
        }

        let status = await profiler.reflexStatus()
        XCTAssertTrue(status.isReflexDriftActive)
        XCTAssertEqual(status.advisoryBanner, "Reflex Drift +400ms — Prefer 5m+")
    }

    func testDisciplineAuditorSeparatesSystemFollowedVsOffSignalFOMO() {
        let signals = [
            ShadowSignalRecord(id: "s1", symbol: "EURUSD_otc", direction: .call, candleOpenTime: 1000, targetExpiryTime: 1300, entryPrice: 1.10, outcome: "win", createdAt: 1000),
            ShadowSignalRecord(id: "s2", symbol: "GBPUSD_otc", direction: .put, candleOpenTime: 2000, targetExpiryTime: 2300, entryPrice: 1.25, outcome: "win", createdAt: 2000)
        ]
        let fills = [
            // System-Followed win matching s1
            PassiveFillRecord(orderID: "f1", symbol: "EURUSD_otc", direction: .call, stake: 10, openTime: 1005, expiryTime: 1300, profit: 8.5, isWin: true),
            // Off-Signal FOMO loss (no matching signal)
            PassiveFillRecord(orderID: "f2", symbol: "USDJPY_otc", direction: .call, stake: 20, openTime: 5000, expiryTime: 5300, profit: -20.0, isWin: false)
        ]

        let report = DisciplineAuditor.audit(settledFills: fills, shadowSignals: signals)
        XCTAssertEqual(report.systemFollowedCount, 1)
        XCTAssertEqual(report.systemFollowedWins, 1)
        XCTAssertEqual(report.systemFollowedPnL, 8.5, accuracy: 1e-6)
        XCTAssertEqual(report.offSignalFOMOCount, 1)
        XCTAssertEqual(report.offSignalFOMOPnL, -20.0, accuracy: 1e-6)
        XCTAssertEqual(report.hesitationMissCount, 1) // s2 was a winning signal not traded
        XCTAssertEqual(report.netDisciplineTaxDollars, 20.0, accuracy: 1e-6)
    }

    func testOTCL5RForensicsStaysGatedBelow50InTradeSamples() async {
        let radar = OTCToxicPairRadar()
        for i in 0..<25 {
            let candle = ClosedCandle(
                symbol: "EURUSD_otc", timeframe: .m1, openTime: TimeInterval(1000 + i * 60),
                open: 1.1000, high: 1.1010, low: 1.0990, close: 1.0995, second55Price: 1.1005
            )
            await radar.recordClosedOTCCandleL5R(symbol: "EURUSD_otc", candle: candle, hadActiveOrder: true)
        }
        let gated = await radar.l5rForensicsReport(for: "EURUSD_otc")
        XCTAssertFalse(gated.isSampleSufficient)
        XCTAssertNil(gated.pValue)
        XCTAssertEqual(gated.statusLabel, "Collecting sample (25/50)")
    }
}
