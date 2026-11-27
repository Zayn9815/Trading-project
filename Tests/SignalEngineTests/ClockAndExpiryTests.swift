import XCTest
@testable import KryosSignal

final class ClockAndExpiryTests: XCTestCase {

    func testHampelMinDelayClockSyncRejectsJitterSpikes() async {
        let clock = ServerClockSync()
        let trueOffset: Double = 1_700_000_000.0
        await clock.ingestPingRTT(0.080) // minRTT/2 = 0.040

        for i in 0..<30 {
            let mono = 100.0 + Double(i)
            // Inject occasional +2.5s downlink lag burst (which makes serverTs - mono drop by 2.5s)
            let lagBurst = (i % 7 == 0) ? 2.5 : 0.01
            let serverTs = trueOffset + mono - lagBurst
            await clock.ingestTick(serverTimestamp: serverTs, monotonicArrivalSec: mono)
        }

        let status = await clock.syncStatus()
        switch status {
        case .synced(let offset, let minRTT, _):
            XCTAssertEqual(minRTT, 0.080, accuracy: 1e-6)
            // Offset should remain tightly close to trueOffset + 0.03 (not pulled down by 2.5s bursts)
            XCTAssertEqual(offset, trueOffset + 0.03, accuracy: 0.05)
        case .unsynced:
            XCTFail("Expected clock to be synced after 30 ticks")
        }

        // Network change resets to unsynced
        await clock.resetForNetworkChange()
        let resetStatus = await clock.syncStatus()
        if case .unsynced(let n) = resetStatus {
            XCTAssertEqual(n, 0)
        } else {
            XCTFail("Expected unsynced after network reset")
        }
    }

    func testOneMinute30sPurchaseLockout() {
        let baseMinute: TimeInterval = 1_700_000_040 // floor/60 * 60 = 1_700_000_040
        let clean = BinaryExpiryCalculator.validateExpiry(
            nowServerEpoch: baseMinute + 10.0,
            requestedHorizon: .s60,
            verifiedSlots: ExpiryHorizon.baselineVerifiedSlots
        )
        XCTAssertFalse(clean.isCutoffLocked)
        XCTAssertEqual(clean.targetExpiryEpoch, baseMinute + 60.0)

        let locked = BinaryExpiryCalculator.validateExpiry(
            nowServerEpoch: baseMinute + 35.0,
            requestedHorizon: .s60,
            verifiedSlots: ExpiryHorizon.baselineVerifiedSlots
        )
        XCTAssertTrue(locked.isCutoffLocked)
        XCTAssertEqual(locked.targetExpiryEpoch, baseMinute + 120.0)
    }

    func testOUHalfLifeResolvesUnverifiedS180ToS300() {
        // Baseline verified slots: [.s60, .s300, .s1800, .s3600] (s180 is NOT verified)
        // Tie between s60 (diff 120) and s300 (diff 120) breaks toward the LONGER duration -> s300
        let resolved = ExpiryHorizon.s180.resolved(against: ExpiryHorizon.baselineVerifiedSlots)
        XCTAssertEqual(resolved, .s300)

        let ouMap = BinaryExpiryCalculator.resolveHorizonFromOU(
            halfLifeBars: 3.0,
            signalTimeframe: .m1,
            defaultHorizon: .s300,
            verifiedSlots: ExpiryHorizon.baselineVerifiedSlots
        )
        XCTAssertEqual(ouMap.requested, .s180)
        XCTAssertEqual(ouMap.effective, .s300)
        XCTAssertTrue(ouMap.didFallback)
    }

    func testLiveFX1hRolloverBlackoutSuppression() {
        // 21:30 GMT -> 22:30 GMT crosses 21:55–22:10 GMT rollover blackout
        let dayStart: TimeInterval = floor(1_700_000_000.0 / 86_400.0) * 86_400.0
        let entry = dayStart + 21.5 * 3600.0
        let expiry = entry + 3600.0
        XCTAssertTrue(BinaryExpiryCalculator.crossesLiveFXRolloverBlackout(
            entryServerEpoch: entry, expiryServerEpoch: expiry, marketKind: .live, horizon: .s3600
        ))
        // OTC is exempt from FX rollover blackout
        XCTAssertFalse(BinaryExpiryCalculator.crossesLiveFXRolloverBlackout(
            entryServerEpoch: entry, expiryServerEpoch: expiry, marketKind: .otc, horizon: .s3600
        ))
    }
}
