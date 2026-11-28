import XCTest
@testable import KryosSignal

final class AdvancedMathPsychologyDOMTests: XCTestCase {

    private func makeCandles(count: Int, trendPerBar: Double, alternatingNoise: Double = 0.0) -> [ClosedCandle] {
        var bars: [ClosedCandle] = []
        var price = 1.1000
        let baseTime: TimeInterval = 1_700_000_000
        for i in 0..<count {
            let delta = trendPerBar + ((i % 2 == 0) ? alternatingNoise : -alternatingNoise)
            let open = price
            let close = max(0.01, open + delta)
            let high = max(open, close) + 0.0003
            let low = min(open, close) - 0.0003
            bars.append(ClosedCandle(
                symbol: "EURUSD_otc",
                timeframe: .m1,
                openTime: baseTime + Double(i) * 60.0,
                open: open,
                high: high,
                low: low,
                close: close
            ))
            price = close
        }
        return bars
    }

    func testAdvancedQuantMathSnapshotAndEntropyBounds() {
        let trendBars = makeCandles(count: 120, trendPerBar: 0.0004)
        let snap = AdvancedQuantMath.evaluateSnapshot(candles: trendBars, timeframe: .m1)

        XCTAssertTrue(snap.entropy.permutationEntropy.isFinite)
        XCTAssertGreaterThanOrEqual(snap.entropy.permutationEntropy, 0.0)
        XCTAssertLessThanOrEqual(snap.entropy.permutationEntropy, 1.0)
        XCTAssertTrue(snap.kalman3.velocity.isFinite)
        XCTAssertTrue(snap.kalman3.acceleration.isFinite)
        XCTAssertTrue(snap.rangeVolatility.garchSigma.isFinite)
        XCTAssertGreaterThanOrEqual(snap.quantEdgeScore, 0.0)
        XCTAssertLessThanOrEqual(snap.quantEdgeScore, 100.0)

        let monotone = ContiguousArray((0..<60).map { 1.0 + Double($0) * 0.001 })
        let hTrend = AdvancedQuantMath.permutationEntropy(values: monotone, order: 3, delay: 1)
        XCTAssertLessThan(hTrend, 0.25, "Strictly monotone series must have low permutation entropy")
    }

    func testMarketPsychologyCrowdTrapAndFatigue() {
        let bars = makeCandles(count: 60, trendPerBar: 0.0002)
        let regime = RegimeClassifier.evaluate(candles: bars, timeframe: .m1, marketKind: .otc)

        let crowdedCall = MarketPsychologyEngine.evaluate(
            candles: bars,
            regime: regime,
            marketKind: .otc,
            crowdCallRatio: 0.85,
            atr14: 0.0005,
            consecutiveLosses: 0,
            reflexLagMs: 150
        )
        XCTAssertGreaterThan(crowdedCall.herdTrapRisk, 40.0)

        let fatigued = MarketPsychologyEngine.evaluate(
            candles: bars,
            regime: regime,
            marketKind: .otc,
            crowdCallRatio: 0.50,
            atr14: 0.0005,
            consecutiveLosses: 3,
            reflexLagMs: 950
        )
        XCTAssertGreaterThan(fatigued.traderReadinessPenalty, 0.0)
    }

    func testDOMCrossValidatorDetectsDivergenceAndHealthyMatch() {
        let validator = DOMCrossValidator()
        let now: TimeInterval = 1_700_005_000
        let tick = TickEvent(
            symbol: "EURUSD_otc",
            serverTimestamp: now,
            monotonicArrivalSec: 100.0,
            price: 1.1000,
            source: .sniffer
        )
        let info = InstrumentInfo(
            numericID: 1,
            symbol: "EURUSD_otc",
            displayName: "EUR/USD (OTC)",
            marketKind: .otc,
            isOpen: true,
            standardPayoutPct: 85,
            turboPayoutPct: 85,
            updatedAt: now
        )

        let healthySnap = DOMMarketSnapshot(
            activeAssetName: "EUR/USD (OTC)",
            normalizedSymbol: "EURUSD_otc",
            isOTC: true,
            displayedPrice: 1.10001,
            payoutPercent: 85.0,
            expiryText: "00:45",
            expirySecondsRemaining: 45,
            chartTimeframeText: "1m",
            sentimentCallRatio: 0.52,
            accountMode: .demo,
            displayedBalance: 10000,
            openTradesCount: 0,
            recentDealsSummary: [],
            isMarketClosedBannerVisible: false,
            isConnectionWarningVisible: false,
            domTimestamp: now,
            selectorHealthScore: 0.90
        )
        let okRes = validator.validate(
            snapshot: healthySnap,
            activeChartSymbol: "EURUSD_otc",
            latestTick: tick,
            instrument: info,
            expectedIsDemo: true,
            nowEpoch: now
        )
        XCTAssertFalse(okRes.hasBlockingDivergence)
        XCTAssertGreaterThanOrEqual(okRes.confirmationScore, 70.0)

        let closedSnap = DOMMarketSnapshot(
            activeAssetName: "EUR/USD (OTC)",
            normalizedSymbol: "EURUSD_otc",
            isOTC: true,
            displayedPrice: 1.15000,
            payoutPercent: 60.0,
            expiryText: nil,
            expirySecondsRemaining: nil,
            chartTimeframeText: "1m",
            sentimentCallRatio: nil,
            accountMode: .demo,
            displayedBalance: nil,
            openTradesCount: 0,
            recentDealsSummary: [],
            isMarketClosedBannerVisible: true,
            isConnectionWarningVisible: false,
            domTimestamp: now,
            selectorHealthScore: 0.80
        )
        let badRes = validator.validate(
            snapshot: closedSnap,
            activeChartSymbol: "EURUSD_otc",
            latestTick: tick,
            instrument: info,
            expectedIsDemo: true,
            nowEpoch: now
        )
        XCTAssertTrue(badRes.hasBlockingDivergence)
    }

    func testManualScanReturnsStructuredDiagnosticResult() async {
        let orch = SignalOrchestrator(
            healthMonitor: TelemetryHealthMonitor(),
            externalFeeds: ExternalFeedsClient()
        )
        let res = await orch.runManualScan(
            symbol: "EURUSD_otc",
            freshDOMSnapshot: nil,
            nowServerEpoch: 1_700_005_000
        )
        XCTAssertEqual(res.symbol, "EURUSD_otc")
        XCTAssertFalse(res.verdict.isActionable, "With <30 bars, Manual Scan should cleanly report NO TRADE with reasons")
        XCTAssertFalse(res.verdict.noTradeReasons.isEmpty)
    }
}
