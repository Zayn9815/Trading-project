import XCTest
import GRDB
@testable import KryosSignal

final class ProtocolAndStorageTests: XCTestCase {

    func test451FIFOBinaryQueueBinding() async {
        let parser = QuotexFrameParser()

        let h1 = "451-[\"quotes/stream\",{\"_placeholder\":true,\"num\":0}]"
        let h2 = "451-[\"depth\",{\"_placeholder\":true,\"num\":0}]"

        _ = await parser.parseTextFrame(h1, monotonicArrivalSec: 1.0)
        _ = await parser.parseTextFrame(h2, monotonicArrivalSec: 1.1)
        let pending = await parser.pendingBinaryCount()
        XCTAssertEqual(pending, 2)

        // First binary payload binds to quotes/stream (with leading 0x04 marker)
        var bin1 = Data([0x04])
        bin1.append("[[\"EURUSD_otc\",1700000100.5,1.08425]]".data(using: .utf8)!)
        let ev1 = await parser.parseBinaryFrame(bin1, monotonicArrivalSec: 1.2)
        if case .tick(let t) = ev1.first {
            XCTAssertEqual(t.symbol, "EURUSD_otc")
            XCTAssertEqual(t.price, 1.08425, accuracy: 1e-6)
        } else {
            XCTFail("Expected tick from first FIFO binary frame")
        }

        // Second binary payload binds to depth
        let bin2 = "{\"asset\":\"EURUSD_otc\",\"callRatio\":0.78}".data(using: .utf8)!
        let ev2 = await parser.parseBinaryFrame(bin2, monotonicArrivalSec: 1.3)
        if case .depthSentimentUpdated(let sym, let ratio) = ev2.first {
            XCTAssertEqual(sym, "EURUSD_otc")
            XCTAssertEqual(ratio, 0.78, accuracy: 1e-6)
        } else {
            XCTFail("Expected depth sentiment from second FIFO binary frame")
        }
    }

    func testTelemetryHealthMonitorFailClosedKillSwitches() async {
        let health = TelemetryHealthMonitor(instrumentsTimeoutSec: 60.0)
        await health.recordAuthenticated(at: 100.0)

        let afterTimeout = await health.evaluateTimeout(nowMonotonicSec: 165.0, isAuthenticated: true)
        if case .signalsDisabled = afterTimeout {} else {
            XCTFail("Expected signalsDisabled after 60s timeout without instruments/list")
        }

        await health.recordValidInstrumentsList(at: 170.0)
        let recovered = await health.currentState()
        XCTAssertEqual(recovered, .healthy)

        await health.recordOrderTelemetryFailure("Malformed orders/opened", isDemo: false)
        let blind = await health.currentState()
        if case .riskGuardBlind = blind {} else {
            XCTFail("Expected riskGuardBlind on Real order parse failure")
        }
    }

    func testOTCCrowdTrapVetoPayoutCompressionAndRoundNumberPinning() async {
        // > 70% crowd sentiment vetoes CALL, allows PUT
        let crowd = OTCCrowdTrapShield.evaluate(
            symbol: "EURUSD_otc",
            payoutDecimal: 0.85,
            crowdCallRatio: 0.76,
            currentPrice: 1.10002,
            atr14: 0.0010,
            l5rRate: 0.30
        )
        XCTAssertTrue(crowd.isSentimentVetoedForCall)
        XCTAssertFalse(crowd.isSentimentVetoedForPut)
        XCTAssertTrue(crowd.isRoundNumberPinRisk)
        XCTAssertTrue(crowd.blocks(direction: .call, hasConfirmedSweepReclaimWick: true))
        XCTAssertTrue(crowd.blocks(direction: .put, hasConfirmedSweepReclaimWick: false))
        XCTAssertFalse(crowd.blocks(direction: .put, hasConfirmedSweepReclaimWick: true))

        // >= 5 percentage-point payout compression within 10m floors ToxicScore at 75
        let radar = OTCToxicPairRadar()
        await radar.recordPayout(symbol: "EURUSD_otc", turboPayoutPct: 89.0, timestamp: 1000.0)
        let reading = await radar.evaluate(
            symbol: "EURUSD_otc",
            recentCandles: [],
            chop14: 30.0,
            tickJitterCV: 0.05,
            currentTurboPayoutPct: 83.0,
            nowTimestamp: 1200.0
        )
        XCTAssertTrue(reading.payoutCompressionOverrideActive)
        XCTAssertGreaterThanOrEqual(reading.score, 75.0)
        XCTAssertEqual(reading.band, .toxic)
    }

    func testPhysicalFourPoolDatabaseIsolationCheckConstraints() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kryos_db_\(UUID().uuidString)", isDirectory: true)
        let db = try DatabaseBootstrap(baseDirectory: dir)

        // Attempting to insert is_demo = 1 into ledger_real.sqlite MUST fail SQLite CHECK (is_demo = 0)
        XCTAssertThrowsError(try db.realLedgerPool.write { conn in
            try conn.execute(
                sql: "INSERT INTO passive_fills (order_id, is_demo, symbol, direction, stake, open_time, expiry_time) VALUES ('bad1', 1, 'EURUSD', 'call', 10, 100, 160)"
            )
        })

        // Attempting to insert is_demo = 0 into ledger_demo.sqlite MUST fail SQLite CHECK (is_demo = 1)
        XCTAssertThrowsError(try db.demoLedgerPool.write { conn in
            try conn.execute(
                sql: "INSERT INTO passive_fills (order_id, is_demo, symbol, direction, stake, open_time, expiry_time) VALUES ('bad2', 0, 'EURUSD', 'call', 10, 100, 160)"
            )
        })
    }
}
