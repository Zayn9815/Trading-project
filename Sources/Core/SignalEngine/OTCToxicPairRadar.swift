import Foundation

public struct OTCL5RForensicsReport: Sendable, Equatable {
    public let flatCount: Int
    public let flatL5RCount: Int
    public let inTradeCount: Int
    public let inTradeL5RCount: Int
    public let flatL5RRate: Double
    public let inTradeL5RRate: Double
    public let pValue: Double?
    public let isSampleSufficient: Bool
    public let statusLabel: String
}

/// OTC Toxic Pair Radar (0–100) + 5-pt Payout-Compression Override + v1.4 Flat vs. In-Trade L5R Forensics.
public actor OTCToxicPairRadar {
    private struct PayoutSample: Sendable {
        let timestamp: TimeInterval
        let payoutPct: Double
    }

    private struct L5RObservation: Sendable {
        let hadActiveOrder: Bool
        let reversedInLast5s: Bool
    }

    private var payoutHistory: [String: [PayoutSample]] = [:]
    private var l5rObservations: [String: [L5RObservation]] = [:]
    private let compressionWindowSec: TimeInterval = 600.0 // 10 minutes
    public static let minInTradeForensicsSample = 50

    public init() {}

    public func recordPayout(symbol: String, turboPayoutPct: Double, timestamp: TimeInterval) {
        var list = payoutHistory[symbol] ?? []
        list.append(PayoutSample(timestamp: timestamp, payoutPct: turboPayoutPct))
        list.removeAll { (timestamp - $0.timestamp) > compressionWindowSec }
        payoutHistory[symbol] = list
    }

    /// Records a closed OTC candle's `:55 -> :60` reversal (`L5R`) tagged with whether the user passively held an open order.
    public func recordClosedOTCCandleL5R(symbol: String, candle: ClosedCandle, hadActiveOrder: Bool) {
        guard let p55 = candle.second55Price else { return }
        let preDir = p55 - candle.open
        let finalDir = candle.close - candle.open
        let reversed = (preDir > 0 && finalDir < 0) || (preDir < 0 && finalDir > 0)
        var obs = l5rObservations[symbol] ?? []
        obs.append(L5RObservation(hadActiveOrder: hadActiveOrder, reversedInLast5s: reversed))
        if obs.count > 1000 {
            obs.removeFirst(obs.count - 1000)
        }
        l5rObservations[symbol] = obs
    }

    /// Returns Flat vs. In-Trade L5R Forensics. Strictly gated behind `"Collecting sample (X/50)"` below 50 in-trade samples.
    public func l5rForensicsReport(for symbol: String) -> OTCL5RForensicsReport {
        let obs = l5rObservations[symbol] ?? []
        let flat = obs.filter { !$0.hadActiveOrder }
        let inTrade = obs.filter { $0.hadActiveOrder }
        let flatRev = flat.filter(\.reversedInLast5s).count
        let inTradeRev = inTrade.filter(\.reversedInLast5s).count
        let flatRate = flat.isEmpty ? 0.0 : Double(flatRev) / Double(flat.count)
        let inTradeRate = inTrade.isEmpty ? 0.0 : Double(inTradeRev) / Double(inTrade.count)

        guard inTrade.count >= Self.minInTradeForensicsSample else {
            return OTCL5RForensicsReport(
                flatCount: flat.count,
                flatL5RCount: flatRev,
                inTradeCount: inTrade.count,
                inTradeL5RCount: inTradeRev,
                flatL5RRate: flatRate,
                inTradeL5RRate: inTradeRate,
                pValue: nil,
                isSampleSufficient: false,
                statusLabel: "Collecting sample (\(inTrade.count)/\(Self.minInTradeForensicsSample))"
            )
        }

        let pVal = StatisticalCalibration.twoProportionZTestPValue(
            k1: flatRev,
            n1: max(1, flat.count),
            k2: inTradeRev,
            n2: inTrade.count
        )
        return OTCL5RForensicsReport(
            flatCount: flat.count,
            flatL5RCount: flatRev,
            inTradeCount: inTrade.count,
            inTradeL5RCount: inTradeRev,
            flatL5RRate: flatRate,
            inTradeL5RRate: inTradeRate,
            pValue: pVal,
            isSampleSufficient: true,
            statusLabel: String(format: "p = %.4f", pVal)
        )
    }

    public func evaluate(
        symbol: String,
        recentCandles: [ClosedCandle],
        chop14: Double,
        tickJitterCV: Double,
        currentTurboPayoutPct: Double,
        nowTimestamp: TimeInterval
    ) -> ToxicRadarReading {
        recordPayout(symbol: symbol, turboPayoutPct: currentTurboPayoutPct, timestamp: nowTimestamp)

        // 1. L5R rate over last 30 candles with second55Price
        let with55 = recentCandles.suffix(30).filter { $0.second55Price != nil }
        let l5rRate: Double
        if !with55.isEmpty {
            let reversals = with55.filter { c in
                guard let p55 = c.second55Price else { return false }
                return ((p55 - c.open) > 0 && (c.close - c.open) < 0) || ((p55 - c.open) < 0 && (c.close - c.open) > 0)
            }.count
            l5rRate = Double(reversals) / Double(with55.count)
        } else {
            l5rRate = 0.0
        }

        // 2. Wick-to-Body Ratio (normalized 0...1)
        let sample = recentCandles.suffix(20)
        var wbrAvg = 0.0
        if !sample.isEmpty {
            var total = 0.0
            for c in sample {
                let body = max(abs(c.close - c.open), 1e-9)
                let wick = max((c.high - c.low) - abs(c.close - c.open), 0.0)
                total += min(wick / body, 4.0) / 4.0
            }
            wbrAvg = total / Double(sample.count)
        }

        // 3. Normalized CHOP14 & tickJitterCV
        let normChop = min(max(chop14 / 100.0, 0.0), 1.0)
        let normJitter = min(max(tickJitterCV / 1.5, 0.0), 1.0)

        var score = 100.0 * (0.40 * l5rRate + 0.25 * wbrAvg + 0.20 * normChop + 0.15 * normJitter)

        // 4. Payout-Compression Override: >= 5 percentage-point drop within 10 minutes OR < 82% floors ToxicScore at 75
        let hist = payoutHistory[symbol] ?? []
        let maxRecentPayout = hist.map(\.payoutPct).max() ?? currentTurboPayoutPct
        let dropped5Pts = (maxRecentPayout - currentTurboPayoutPct) >= 5.0
        let belowFloor = currentTurboPayoutPct < 82.0
        let compressionActive = dropped5Pts || belowFloor
        if compressionActive {
            score = max(score, 75.0)
        }

        return ToxicRadarReading(
            symbol: symbol,
            score: min(max(score, 0.0), 100.0),
            l5rRate: l5rRate,
            wickBodyRatio: wbrAvg,
            chop14: chop14,
            tickJitterCV: tickJitterCV,
            payoutCompressionOverrideActive: compressionActive
        )
    }
}
