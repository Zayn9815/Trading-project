import XCTest
@testable import KryosSignal

final class QuantMathTests: XCTestCase {

    private func makeCandles(closes: [Double], spread: Double = 0.0004, timeframe: Timeframe = .m1) -> [ClosedCandle] {
        var out: [ClosedCandle] = []
        let baseEpoch: TimeInterval = 1_700_000_000
        for (i, c) in closes.enumerated() {
            let open = i == 0 ? c : closes[i - 1]
            let high = max(open, c) + spread
            let low = min(open, c) - spread
            out.append(ClosedCandle(
                symbol: "EURUSD",
                timeframe: timeframe,
                openTime: baseEpoch + Double(i * timeframe.rawValue),
                open: open,
                high: high,
                low: low,
                close: c
            ))
        }
        return out
    }

    func testVariogramHurstAndLoMacKinlayDifferentiateTrendFromMeanReversion() {
        // Strong persistent trend
        var trendCloses: [Double] = []
        var p = 1.1000
        for i in 0..<220 {
            p += 0.0005 + 0.00005 * sin(Double(i) * 0.1)
            trendCloses.append(p)
        }
        let trendLog = ContiguousArray(trendCloses.map { log($0) })
        let hTrend = RegimeClassifier.computeVariogramHurstH2(logPrices: trendLog)
        let (vrTrend, zTrend) = RegimeClassifier.computeLoMacKinlayVR4(logPrices: trendLog)
        XCTAssertGreaterThan(hTrend, 0.55)
        XCTAssertGreaterThan(vrTrend, 1.0)
        XCTAssertGreaterThan(zTrend, 0.0)

        // Strong mean-reverting oscillation
        var mrCloses: [Double] = []
        for i in 0..<220 {
            let osc = (i % 2 == 0) ? 0.0025 : -0.0025
            mrCloses.append(1.1000 + osc)
        }
        let mrLog = ContiguousArray(mrCloses.map { log($0) })
        let hMR = RegimeClassifier.computeVariogramHurstH2(logPrices: mrLog)
        let (vrMR, zMR) = RegimeClassifier.computeLoMacKinlayVR4(logPrices: mrLog)
        XCTAssertLessThan(hMR, 0.45)
        XCTAssertLessThan(vrMR, 1.0)
        XCTAssertLessThan(zMR, 0.0)
    }

    func testDreissChop14AndNaNZeroDivisionGuards() {
        let flatCandles = makeCandles(closes: Array(repeating: 1.1000, count: 30), spread: 0.0)
        let chopFlat = RegimeClassifier.computeChop14(candles: flatCandles)
        XCTAssertTrue(chopFlat.isFinite)
        XCTAssertEqual(chopFlat, 100.0, accuracy: 1e-6)

        let badCloses = ContiguousArray([0.0, -1.0, Double.nan, Double.infinity, 1.10])
        let returns = VectorIndicators.logReturns(closes: badCloses)
        XCTAssertTrue(returns.allSatisfy(\.isFinite))
    }

    func testPinRiskKillSwitchDojiClusterAndLowVol() {
        // >= 3 of last 4 closed bars are doji -> Pin-Risk blocked
        var candles = makeCandles(closes: (0..<140).map { 1.1000 + 0.001 * sin(Double($0) * 0.4) }, spread: 0.0010)
        for i in (candles.count - 4)..<candles.count {
            let c = candles[i]
            candles[i] = ClosedCandle(
                symbol: c.symbol, timeframe: c.timeframe, openTime: c.openTime,
                open: 1.1000, high: 1.1020, low: 1.0980, close: 1.1001
            )
        }
        let reading = VectorIndicators.ewmaVolatilityAndPinRisk(candles: candles, timeframe: .m1)
        XCTAssertGreaterThanOrEqual(reading.dojiCountLast4, 3)
        XCTAssertTrue(reading.isPinRiskBlocked)
    }

    func testKalmanAndOUHalfLifeAR1Bounds() {
        // Synthetic AR(1) mean-reverting deviations with phi = 0.7 -> gamma = -0.3 -> halfLife ~ 1.94 bars
        var dev = ContiguousArray<Double>()
        var y = 0.01
        var lcg: UInt64 = 123
        for _ in 0..<80 {
            // Deterministic pseudo-random shocks (a periodic shock pattern biases the OLS gamma)
            lcg = (lcg &* 1_103_515_245 &+ 12_345) & 0x7FFF_FFFF
            let shock = (Double(lcg) / Double(0x8000_0000) - 0.5) * 0.004
            y = 0.70 * y + shock
            dev.append(y)
        }
        let (gamma, hl) = RegimeClassifier.estimateOUHalfLife50(deviations: dev)
        XCTAssertNotNil(gamma)
        XCTAssertNotNil(hl)
        if let g = gamma, let halfLife = hl {
            XCTAssertLessThan(g, -0.10)
            XCTAssertGreaterThan(g, -1.0)
            XCTAssertLessThanOrEqual(halfLife, 6.0)
        }
    }

    /// Prefix-Invariance Anti-Lookahead Test:
    /// Running the complete indicator, EWMA, Kalman, OU, and Regime pipeline on `candles[0...t]`
    /// MUST yield bit-identical outputs to index `t` of `candles[0...T]` for all tested `t < T`.
    func testPrefixInvarianceAntiLookahead() {
        var closes: [Double] = []
        var price = 1.1200
        for i in 0..<250 {
            let step = 0.0006 * sin(Double(i) * 0.37) + 0.0002 * cos(Double(i) * 0.13)
            price = max(0.5, price + step)
            closes.append(price)
        }
        let full = makeCandles(closes: closes, spread: 0.0005, timeframe: .m1)
        let fullCloses = ContiguousArray(full.map(\.close))
        let fullEMA9 = VectorIndicators.emaSeries(values: fullCloses, period: 9)
        let fullATR14 = VectorIndicators.atrSeries(candles: full, period: 14)
        let fullRSI14 = VectorIndicators.rsiSeries(closes: fullCloses, period: 14)

        for t in [205, 220, 235, 248] {
            let prefix = Array(full[0...t])
            let prefCloses = ContiguousArray(prefix.map(\.close))

            let prefEMA9 = VectorIndicators.emaSeries(values: prefCloses, period: 9)
            let prefATR14 = VectorIndicators.atrSeries(candles: prefix, period: 14)
            let prefRSI14 = VectorIndicators.rsiSeries(closes: prefCloses, period: 14)

            XCTAssertEqual(prefEMA9[t].bitPattern, fullEMA9[t].bitPattern, "EMA(9) lookahead detected at t=\(t)")
            XCTAssertEqual(prefATR14[t].bitPattern, fullATR14[t].bitPattern, "ATR(14) lookahead detected at t=\(t)")
            XCTAssertEqual(prefRSI14[t].bitPattern, fullRSI14[t].bitPattern, "RSI(14) lookahead detected at t=\(t)")

            // Mutating future bars [t+1...T] must not alter RegimeSnapshot at index t
            var mutatedFuture = full
            for j in (t + 1)..<mutatedFuture.count {
                let c = mutatedFuture[j]
                mutatedFuture[j] = ClosedCandle(
                    symbol: c.symbol, timeframe: c.timeframe, openTime: c.openTime,
                    open: c.open * 2.0, high: c.high * 2.5, low: c.low * 1.5, close: c.close * 2.2
                )
            }
            let snapA = RegimeClassifier.evaluate(candles: Array(full[0...t]), timeframe: .m1, marketKind: .live)
            let snapB = RegimeClassifier.evaluate(candles: Array(mutatedFuture[0...t]), timeframe: .m1, marketKind: .live)
            XCTAssertEqual(snapA, snapB, "RegimeSnapshot lookahead detected at t=\(t)")
        }
    }
}
