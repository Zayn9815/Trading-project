import XCTest
@testable import KryosSignal

final class CalibrationAndPromotionTests: XCTestCase {

    private func makeTempBootstrap() throws -> DatabaseBootstrap {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kryos_cal_\(UUID().uuidString)", isDirectory: true)
        return try DatabaseBootstrap(baseDirectory: dir)
    }

    private func makeCandidate(
        symbol: String,
        strategy: StrategyID = .otcExhaustion1m5m,
        entryMode: EntryMode = .nextCandle,
        expiry: ExpiryHorizon = .s300,
        openTime: TimeInterval
    ) -> SignalCandidate {
        let regime = RegimeSnapshot(
            regime: .meanReverting, hurstH2: 0.39, varianceRatio4: 0.7, zStar4: -2.0,
            chop14: 45.0, ewmaVolatility: 0.001, ewmaVolPercentile120: 0.6,
            isPinRiskBlocked: false, kalmanLevel: 1.10, kalmanVelocity: 0.0,
            kalmanInnovationZ: -1.5, ouGamma: -0.3, ouHalfLifeBars: 2.0,
            session: .asian, regimeWeight: 0.92
        )
        let bucket = StrategyBucketKey(
            symbol: symbol, marketKind: .otc, signalTimeframe: .m5,
            expiryHorizon: expiry, strategyID: strategy, entryMode: entryMode
        )
        return SignalCandidate(
            bucket: bucket, displayName: symbol, tickSource: .sniffer, direction: .call,
            entryMode: entryMode, candleOpenTime: openTime, targetExpiryTime: openTime + Double(expiry.rawValue),
            armReferencePrice: 1.1000, entryReferencePrice: 1.1000, payoutDecimal: 0.85,
            setupQualityScore: 85.0, calibratedWinProb: 0.60, expectedValue: 0.11,
            toxicScore: 15.0, ouHalfLifeBars: 2.0, rollingBucketWinRate: nil,
            rollingBucketSampleCount: 0, regime: regime, rankScore: 0.1,
            promotionStatus: .shadowOnly, isShadowOnly: true
        )
    }

    func testBetaBinomialShrinkageAtN0DefaultsToBreakEven() {
        let res = StatisticalCalibration.calibrate(CalibrationInput(
            labOOSWinRate: nil, labOOSTrades: 0, forwardWins: 0, forwardNonTie: 0, payoutDecimal: 0.85
        ))
        XCTAssertTrue(res.calibratedWinProb.isFinite)
        XCTAssertEqual(res.priorProb, 1.0 / 1.85, accuracy: 1e-9)
        XCTAssertLessThan(res.expectedValue, 0.0)
    }

    func testNextCandleAndCurrentCandleNeverShareBucketStats() async throws {
        let db = try makeTempBootstrap()
        let store = ShadowSignalStore(pool: db.shadowPool)

        let cNext = makeCandidate(symbol: "EURUSD_otc", entryMode: .nextCandle, openTime: 1000)
        let cCur = makeCandidate(symbol: "EURUSD_otc", entryMode: .currentCandle, openTime: 1000)

        try await store.recordSignal(cNext)
        try await store.recordSignal(cCur)
        try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: 2000, closePrice: 1.1050)

        let nextStats = try await store.pooledCalibrationStats(for: cNext.bucket.pooledKey)
        let curStats = try await store.pooledCalibrationStats(for: cCur.bucket.pooledKey)
        XCTAssertEqual(nextStats.totalNonTie, 1)
        XCTAssertEqual(curStats.totalNonTie, 1)
        XCTAssertNotEqual(nextStats.pooledKey, curStats.pooledKey)
    }

    func testFourConsecutiveLossQuarantineAnd15TradeShadowRecovery() async throws {
        let db = try makeTempBootstrap()
        let store = ShadowSignalStore(pool: db.shadowPool)
        let pooledKey = PooledStrategyKey(strategyID: .otcExhaustion1m5m, marketKind: .otc, expiryHorizon: .s300, entryMode: .nextCandle)

        // 4 consecutive losses trigger coolingDown quarantine
        for i in 0..<4 {
            let t = TimeInterval(10_000 + i * 600)
            let sig = makeCandidate(symbol: "EURUSD_otc", openTime: t)
            try await store.recordSignal(sig)
            try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: t + 300, closePrice: 1.0950)
        }
        let quarantined = try await store.pooledCalibrationStats(for: pooledKey)
        XCTAssertTrue(quarantined.isCoolingDownQuarantine)
        XCTAssertEqual(quarantined.consecutiveLosses, 4)

        // 14 recovery wins is still < 15 -> remains quarantined
        for i in 0..<14 {
            let t = TimeInterval(20_000 + i * 600)
            let sig = makeCandidate(symbol: "EURUSD_otc", openTime: t)
            try await store.recordSignal(sig)
            try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: t + 300, closePrice: 1.1050)
        }
        let stillCooling = try await store.pooledCalibrationStats(for: pooledKey)
        XCTAssertTrue(stillCooling.isCoolingDownQuarantine)

        // 15th recovery win exceeds p_BE + 0.05 -> unmutes
        let t15 = TimeInterval(20_000 + 14 * 600)
        let sig15 = makeCandidate(symbol: "EURUSD_otc", openTime: t15)
        try await store.recordSignal(sig15)
        try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: t15 + 300, closePrice: 1.1050)

        let recovered = try await store.pooledCalibrationStats(for: pooledKey)
        XCTAssertFalse(recovered.isCoolingDownQuarantine)
    }

    func testThreeStagePromotionAndPooledHolmBonferroni() async throws {
        let db = try makeTempBootstrap()
        let store = ShadowSignalStore(pool: db.shadowPool)
        let keyWin = PooledStrategyKey(strategyID: .otcExhaustion1m5m, marketKind: .otc, expiryHorizon: .s300, entryMode: .nextCandle)
        let keyFail = PooledStrategyKey(strategyID: .otcDriftContinuation1m5m, marketKind: .otc, expiryHorizon: .s300, entryMode: .nextCandle)

        // Promote both to demoForwardTesting via Lab
        try await store.recordLabPromotionResult(pooledKey: keyWin, passedDemoGate: true, oosWinRate: 0.61, oosTrades: 220)
        try await store.recordLabPromotionResult(pooledKey: keyFail, passedDemoGate: true, oosWinRate: 0.56, oosTrades: 220)

        // Add 200 winning-edge trades (135 wins / 200 = 67.5% vs pBE 54.05%) on keyWin
        // and 20 failing trades on keyFail (must stay in Holm M = 2)
        for i in 0..<200 {
            let t = TimeInterval(50_000 + i * 400)
            let sig = makeCandidate(symbol: "EURUSD_otc", strategy: .otcExhaustion1m5m, openTime: t)
            try await store.recordSignal(sig)
            let isWin = (i % 3 != 0) // ~66.7% WR, no 4-loss streak
            try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: t + 300, closePrice: isWin ? 1.1050 : 1.0950)
        }
        for i in 0..<20 {
            let t = TimeInterval(150_000 + i * 400)
            let sig = makeCandidate(symbol: "EURUSD_otc", strategy: .otcDriftContinuation1m5m, openTime: t)
            try await store.recordSignal(sig)
            let isWin = (i % 2 == 0) // 50% WR < pBE
            try await store.gradeExpiredSignals(symbol: "EURUSD_otc", expiryTime: t + 300, closePrice: isWin ? 1.1050 : 1.0950)
        }

        await store.updateSelectedSymbolsForHolm(["EURUSD_otc"])
        try await store.recomputePooledHolmBonferroniAndPromotions()

        let winStats = try await store.pooledCalibrationStats(for: keyWin)
        let failStats = try await store.pooledCalibrationStats(for: keyFail)

        XCTAssertEqual(winStats.totalBucketsTestedM, 2, "Failed evaluated bucket must remain in Holm M")
        XCTAssertTrue(winStats.holmAdjustedSignificant)
        XCTAssertEqual(winStats.promotionStatus, .realEligible)
        XCTAssertEqual(failStats.promotionStatus, .demoForwardTesting)
    }
}
