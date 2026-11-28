import XCTest
@testable import KryosSignal

final class AntiFlipAndConsensusTests: XCTestCase {

    private func makeRegime(
        regime: MarketRegime = .trending,
        hurst: Double = 0.64,
        vr4: Double = 1.35,
        zStar4: Double = 2.4,
        chop14: Double = 32.0,
        ewmaVol: Double = 0.0012,
        kalmanVelocity: Double = 0.0005,
        ouHalfLife: Double? = 4.0
    ) -> RegimeSnapshot {
        RegimeSnapshot(
            regime: regime,
            hurstH2: hurst,
            varianceRatio4: vr4,
            zStar4: zStar4,
            chop14: chop14,
            ewmaVolatility: ewmaVol,
            ewmaVolPercentile120: 0.55,
            isPinRiskBlocked: false,
            kalmanLevel: 1.1000,
            kalmanVelocity: kalmanVelocity,
            kalmanInnovationZ: 0.5,
            ouGamma: -0.18,
            ouHalfLifeBars: ouHalfLife,
            session: .londonNYOverlap,
            regimeWeight: 1.0
        )
    }

    private func makeCandidate(
        symbol: String = "EURUSD_otc",
        tf: Timeframe = .m1,
        direction: TradeDirection,
        candleOpen: TimeInterval = 1_700_000_040,
        price: Double = 1.1000
    ) -> SignalCandidate {
        let bucket = StrategyBucketKey(
            symbol: symbol,
            marketKind: .otc,
            signalTimeframe: tf,
            expiryHorizon: .s60,
            strategyID: .otcDriftContinuation1m5m,
            entryMode: .nextCandle
        )
        return SignalCandidate(
            bucket: bucket,
            displayName: "EUR/USD (OTC)",
            tickSource: .sniffer,
            direction: direction,
            entryMode: .nextCandle,
            candleOpenTime: candleOpen,
            targetExpiryTime: candleOpen + 120,
            armReferencePrice: price,
            entryReferencePrice: price,
            payoutDecimal: 0.85,
            setupQualityScore: 84.0,
            calibratedWinProb: 0.60,
            expectedValue: 0.11,
            toxicScore: 15.0,
            ouHalfLifeBars: 4.0,
            rollingBucketWinRate: 0.60,
            rollingBucketSampleCount: 40,
            regime: makeRegime(),
            rankScore: 0.10,
            promotionStatus: .realEligible,
            isShadowOnly: false,
            convictionScore: 82.0,
            consensusSummary: "2/2 aligned",
            psychologyScore: 78.0,
            domVerified: true,
            isCandleLocked: true
        )
    }

    func testSignalStabilityGuardNeverFlipsMidCandle() async {
        let guardActor = SignalStabilityGuard()
        let openTime: TimeInterval = 1_700_000_040

        let first = await guardActor.evaluateAndLock(
            symbol: "EURUSD_otc",
            timeframe: .m1,
            candleOpenTime: openTime,
            direction: .call,
            phase: .preCloseArming,
            qualityScore: 80.0,
            nowServerEpoch: openTime + 55,
            commitAsEmitted: false
        )
        if case .allow = first {} else {
            XCTFail("Expected initial direction lock to be allowed, got \(first)")
        }

        let flipAttempt = await guardActor.evaluateAndLock(
            symbol: "EURUSD_otc",
            timeframe: .m1,
            candleOpenTime: openTime,
            direction: .put,
            phase: .preCloseArming,
            qualityScore: 95.0,
            nowServerEpoch: openTime + 56,
            commitAsEmitted: false
        )
        if case .reject = flipAttempt {} else {
            XCTFail("Expected opposite direction flip on same candle to be rejected, got \(flipAttempt)")
        }
    }

    func testArmingStateMachineAbortsOnMidCandleFlipInsteadOfFlipping() async {
        let fsm = ArmingStateMachine()
        let openTime: TimeInterval = 1_700_000_040

        let callCand = makeCandidate(direction: .call, candleOpen: openTime, price: 1.1000)
        let st1 = await fsm.evaluatePreCloseArming(
            candidate: callCand,
            secondsToClose: 5,
            currentPrice: 1.1000,
            zScore: 2.2,
            zConfirmThreshold: 1.8
        )
        if case .arming(let c, _) = st1 {
            XCTAssertEqual(c.direction, .call)
        } else {
            XCTFail("Expected arming state, got \(st1)")
        }

        let putCand = makeCandidate(direction: .put, candleOpen: openTime, price: 1.0995)
        let st2 = await fsm.evaluatePreCloseArming(
            candidate: putCand,
            secondsToClose: 4,
            currentPrice: 1.0995,
            zScore: 2.5,
            zConfirmThreshold: 1.8
        )
        if case .aborted(_, let reason) = st2 {
            XCTAssertTrue(reason.lowercased().contains("anti-flip") || reason.lowercased().contains("invalidated"))
        } else {
            XCTFail("Expected aborted state on mid-candle direction flip, got \(st2)")
        }
    }

    func testIntrabarEvaluatorFiresAtMostOncePerCandle() async {
        let evaluator = IntrabarEvaluator()
        let openTime: TimeInterval = 1_700_000_100
        let forming = FormingCandle(
            symbol: "EURUSD_otc",
            timeframe: .m5,
            openTime: openTime,
            open: 1.1000,
            high: 1.1010,
            low: 1.0995,
            close: 1.1008,
            priceAtT0: 1.1000,
            priceAtT05: 1.1002,
            priceAtT10: 1.1004,
            priceAtT20: 1.1006,
            second55Price: nil,
            lastTickServerTime: openTime + 5
        )

        var firedCount = 0
        for sec in 1...10 {
            let dir: TradeDirection = sec <= 4 ? .call : .put
            if let _ = await evaluator.evaluateTick(
                symbol: "EURUSD_otc",
                timeframe: .m5,
                forming: forming,
                nowServerEpoch: openTime + Double(sec),
                nowMonotonicSec: Double(sec),
                isCutoffLocked: false,
                proposedDirection: dir
            ) {
                firedCount += 1
            }
        }
        XCTAssertEqual(firedCount, 1, "IntrabarEvaluator must fire at most once per candle and never flip to PUT later in the same candle")
    }

    func testConsensusHardVetoesConflictingStrategies() {
        let callSetup = RawStrategySetup(
            strategyID: .liveTrendPullback1m5m,
            direction: .call,
            requestedExpiry: .s300,
            setupQualityScore: 84.0,
            hasConfirmedSweepReclaimWick: false,
            notes: "Bullish pullback"
        )
        let putSetup = RawStrategySetup(
            strategyID: .liveMeanReversion1m5m,
            direction: .put,
            requestedExpiry: .s300,
            setupQualityScore: 83.0,
            hasConfirmedSweepReclaimWick: true,
            notes: "Bearish reversion"
        )

        let verdict = SignalConsensusEngine.evaluate(ConsensusEvaluationInput(
            setups: [callSetup, putSetup],
            marketKind: .live,
            calibratedWinProb: 0.58,
            payoutDecimal: 0.85,
            payoutFloor: 0.80,
            atr14: 0.0005,
            wsReferencePrice: 1.1000,
            verifiedExpirySlots: ExpiryHorizon.baselineVerifiedSlots,
            math: ConsensusMathContext(regime: makeRegime(), permutationEntropy: 0.65),
            psychology: ConsensusPsychologyContext(),
            dom: .unavailable
        ))

        XCTAssertNil(verdict.selectedSetup)
        XCTAssertNil(verdict.direction)
        XCTAssertFalse(verdict.vetoReasons.isEmpty)
    }

    func testConsensusBoostsAlignedStrategies() {
        let s1 = RawStrategySetup(
            strategyID: .liveTrendPullback1m5m,
            direction: .call,
            requestedExpiry: .s300,
            setupQualityScore: 85.0,
            hasConfirmedSweepReclaimWick: false,
            notes: "Trend pullback"
        )
        let s2 = RawStrategySetup(
            strategyID: .liveVolatilitySqueezeBreakout,
            direction: .call,
            requestedExpiry: .s300,
            setupQualityScore: 88.0,
            hasConfirmedSweepReclaimWick: false,
            notes: "Squeeze breakout"
        )

        let verdict = SignalConsensusEngine.evaluate(ConsensusEvaluationInput(
            setups: [s1, s2],
            marketKind: .live,
            calibratedWinProb: 0.58,
            payoutDecimal: 0.85,
            payoutFloor: 0.80,
            atr14: 0.0005,
            wsReferencePrice: 1.1000,
            verifiedExpirySlots: ExpiryHorizon.baselineVerifiedSlots,
            math: ConsensusMathContext(regime: makeRegime(), permutationEntropy: 0.55, kalmanAcceleration: 0.0002, garchVolatilityRatio: 1.05),
            psychology: ConsensusPsychologyContext(roundNumberReclaimDirection: .call),
            dom: ConsensusDOMContext(isAvailable: true, isMarketOpen: true, domPrice: 1.10002, domPayoutDecimal: 0.85, domCallSentimentRatio: 0.45, staleAgeSeconds: 1.0)
        ))

        XCTAssertEqual(verdict.direction, .call)
        XCTAssertNotNil(verdict.selectedSetup)
        XCTAssertGreaterThanOrEqual(verdict.convictionScore, 68.0)
        XCTAssertEqual(verdict.agreeingStrategies.count, 2)
    }
}
