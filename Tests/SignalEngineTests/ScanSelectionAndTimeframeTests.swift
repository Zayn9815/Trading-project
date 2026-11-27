import XCTest
@testable import KryosSignal

final class ScanSelectionAndTimeframeTests: XCTestCase {

    private func dummyCandidate(
        symbol: String = "EURUSD_otc",
        timeframe: Timeframe = .m1,
        entryMode: EntryMode = .nextCandle,
        armPrice: Double = 1.1000,
        ewmaSigma: Double = 0.0010
    ) -> SignalCandidate {
        let regime = RegimeSnapshot(
            regime: .meanReverting, hurstH2: 0.38, varianceRatio4: 0.72, zStar4: -2.1,
            chop14: 48.0, ewmaVolatility: ewmaSigma, ewmaVolPercentile120: 0.55,
            isPinRiskBlocked: false, kalmanLevel: armPrice, kalmanVelocity: 0.0,
            kalmanInnovationZ: -1.8, ouGamma: -0.35, ouHalfLifeBars: 1.6,
            session: .asian, regimeWeight: 0.92
        )
        let bucket = StrategyBucketKey(
            symbol: symbol, marketKind: .otc, signalTimeframe: timeframe,
            expiryHorizon: .s300, strategyID: .otcExhaustion1m5m, entryMode: entryMode
        )
        return SignalCandidate(
            bucket: bucket, displayName: symbol, tickSource: .sniffer, direction: .call,
            entryMode: entryMode, candleOpenTime: 1_700_000_000, targetExpiryTime: 1_700_000_360,
            armReferencePrice: armPrice, entryReferencePrice: armPrice, payoutDecimal: 0.85,
            setupQualityScore: 84.0, calibratedWinProb: 0.60, expectedValue: 0.11,
            toxicScore: 18.0, ouHalfLifeBars: 1.6, rollingBucketWinRate: 0.62,
            rollingBucketSampleCount: 50, regime: regime, rankScore: 0.09,
            promotionStatus: .demoForwardTesting, isShadowOnly: false
        )
    }

    func testFocusModeEmitsZeroOutboundFramesAndStaysIdle() async {
        let parser = QuotexFrameParser()
        let socket = QuotexSocketActor(frameParser: parser, onEvents: { _ in })
        let cfg = ProtocolConfig()
        await socket.connectIfPermitted(scanMode: .focus, config: cfg, ssid: "test_ssid")
        let st = await socket.currentState()
        let count = await socket.outboundFrameCount()
        XCTAssertEqual(st, .idle)
        XCTAssertEqual(count, 0)
    }

    func testPairRemovalStopsAggregatorAndThermalCapObeysMin() async {
        let health = TelemetryHealthMonitor()
        let feeds = ExternalFeedsClient()
        let orch = SignalOrchestrator(healthMonitor: health, externalFeeds: feeds)

        let pairs = (0..<5).map { i in
            SelectedPairConfig(symbol: "PAIR\(i)_otc", displayName: "PAIR\(i)", marketKind: .otc, sortOrder: i)
        }
        await orch.updateScanConfiguration(scanMode: .watchlist, selectedPairs: pairs, intrabarMasterEnabled: false, verifiedExpirySlots: ExpiryHorizon.baselineVerifiedSlots)
        await orch.updateThermalPairCap(3)

        let active3 = await orch.effectiveActivePairs()
        XCTAssertEqual(active3.count, 3)
        XCTAssertEqual(ThermalBudgetMonitor.effectivePairCap(userSelectionCount: 5, thermalState: .fair), 3)
        XCTAssertEqual(ThermalBudgetMonitor.effectivePairCap(userSelectionCount: 2, thermalState: .fair), 2)

        await orch.removeSelectedPair(symbol: "PAIR0_otc")
        let aggSyms = await orch.activeAggregatorSymbols()
        XCTAssertFalse(aggSyms.contains("PAIR0_otc"))
    }

    func testDisabledTimeframesDoZeroWork() async {
        let agg = CandleAggregator(symbol: "EURUSD", enabledTimeframes: [.m1])
        let tick1 = TickEvent(symbol: "EURUSD", serverTimestamp: 1_700_000_000, monotonicArrivalSec: 1.0, price: 1.10, source: .sniffer)
        let tick2 = TickEvent(symbol: "EURUSD", serverTimestamp: 1_700_000_305, monotonicArrivalSec: 306.0, price: 1.11, source: .sniffer)
        _ = await agg.ingestTick(tick1, livePayoutPct: 82.0, payoutSource: .liveCaptured)
        let res = await agg.ingestTick(tick2, livePayoutPct: 82.0, payoutSource: .liveCaptured)
        XCTAssertNil(res.formingByTimeframe[.m5])
        XCTAssertNil(res.formingByTimeframe[.m30])
        let m5Bars = await agg.closedBars(for: .m5)
        XCTAssertTrue(m5Bars.isEmpty)
    }

    func testArmingPairChangeSettingsChangeImmutableConfirmedAndSlippageGuard() async {
        let fsm = ArmingStateMachine()
        let cand = dummyCandidate(symbol: "EURUSD_otc", timeframe: .m1, armPrice: 1.1000, ewmaSigma: 0.0010)

        // Arm at T-4s
        let s1 = await fsm.evaluatePreCloseArming(candidate: cand, secondsToClose: 4, currentPrice: 1.1000, zScore: 2.0, zConfirmThreshold: 1.65)
        if case .arming = s1 {} else { XCTFail("Expected arming state") }

        // Mid-ARMING pair change -> aborted("pair changed")
        let s2 = await fsm.handlePairChanged(newActiveSymbol: "GBPUSD_otc")
        XCTAssertEqual(s2, .aborted(symbol: "EURUSD_otc", reason: "pair changed"))

        // Re-arm and test mid-ARMING settings change
        _ = await fsm.evaluatePreCloseArming(candidate: cand, secondsToClose: 4, currentPrice: 1.1000, zScore: 2.0, zConfirmThreshold: 1.65)
        let s3 = await fsm.handleSettingsChanged()
        XCTAssertEqual(s3, .aborted(symbol: "EURUSD_otc", reason: "settings changed"))

        // Re-arm and test Late-Tick Slippage Cancel Guard: 0.35 * 0.001 * 1.1000 = 0.000385
        _ = await fsm.evaluatePreCloseArming(candidate: cand, secondsToClose: 4, currentPrice: 1.1000, zScore: 2.0, zConfirmThreshold: 1.65)
        let slipped = await fsm.confirmNextCandle(candidate: cand, currentPrice: 1.1010, nowServerEpoch: 1_700_000_060.15)
        XCTAssertEqual(slipped, .aborted(symbol: "EURUSD_otc", reason: "Missed Entry — Skipped"))

        // Clean confirmation -> CONFIRMED window is immutable to pair/settings changes
        _ = await fsm.evaluatePreCloseArming(candidate: cand, secondsToClose: 4, currentPrice: 1.1000, zScore: 2.0, zConfirmThreshold: 1.65)
        let confirmed = await fsm.confirmNextCandle(candidate: cand, currentPrice: 1.1001, nowServerEpoch: 1_700_000_060.15)
        if case .confirmed = confirmed {} else { XCTFail("Expected confirmed state") }
        let afterPairChange = await fsm.handlePairChanged(newActiveSymbol: "USDJPY_otc")
        XCTAssertEqual(afterPairChange, confirmed)
        let afterSettings = await fsm.handleSettingsChanged()
        XCTAssertEqual(afterSettings, confirmed)
    }

    func testCurrentCandleBlockedOn1mAnd3sDebounceAnd20PctWindow() async {
        XCTAssertFalse(EntryMode.currentCandle.isAllowed(for: .m1))
        XCTAssertTrue(EntryMode.currentCandle.isAllowed(for: .m5))

        let eval = IntrabarEvaluator()
        let openEpoch: TimeInterval = 1_700_000_000
        let forming5m = FormingCandle(
            symbol: "EURUSD_otc", timeframe: .m5, openTime: openEpoch,
            open: 1.10, high: 1.101, low: 1.099, close: 1.1005,
            priceAtT0: 1.10, priceAtT05: nil, priceAtT10: nil, priceAtT20: nil,
            second55Price: nil, lastTickServerTime: openEpoch + 5
        )

        // 1s and 2s spikes must NOT fire
        let r1 = await eval.evaluateTick(symbol: "EURUSD_otc", timeframe: .m5, forming: forming5m, nowServerEpoch: openEpoch + 10, nowMonotonicSec: 10.0, isCutoffLocked: false, proposedDirection: .call)
        let r2 = await eval.evaluateTick(symbol: "EURUSD_otc", timeframe: .m5, forming: forming5m, nowServerEpoch: openEpoch + 11, nowMonotonicSec: 11.0, isCutoffLocked: false, proposedDirection: .call)
        XCTAssertNil(r1)
        XCTAssertNil(r2)

        // 3rd consecutive 1s check fires
        let r3 = await eval.evaluateTick(symbol: "EURUSD_otc", timeframe: .m5, forming: forming5m, nowServerEpoch: openEpoch + 12, nowMonotonicSec: 12.0, isCutoffLocked: false, proposedDirection: .call)
        XCTAssertEqual(r3, .call)

        // Past first 20% window (60s on 5m) must NEVER fire
        for t in 65...70 {
            let late = await eval.evaluateTick(symbol: "EURUSD_otc", timeframe: .m5, forming: forming5m, nowServerEpoch: openEpoch + Double(t), nowMonotonicSec: Double(t), isCutoffLocked: false, proposedDirection: .call)
            XCTAssertNil(late)
        }
    }
}
