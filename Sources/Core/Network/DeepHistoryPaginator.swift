import Foundation

/// Lazy per-selected-pair history warm-start paginator (target: 220 closed bars per enabled timeframe).
/// Prioritizes passive sniffer-captured `history/load` frames; uses at most 2 concurrent fallback workers.
public actor DeepHistoryPaginator {
    public static let targetClosedBars = 220
    private let maxConcurrentWorkers = 2
    private var activeWorkers: Int = 0
    private var pendingIndices: [String: (symbol: String, timeframe: Timeframe)] = [:]

    public init() {}

    /// Filters a passively captured `history/load` chunk to strictly closed bars (`openTime + period <= serverNow`).
    public func filterClosedBars(
        _ bars: [ClosedCandle],
        timeframe: Timeframe,
        serverNow: TimeInterval
    ) -> [ClosedCandle] {
        let period = Double(timeframe.rawValue)
        return bars
            .filter { ($0.openTime + period) <= serverNow }
            .map { bar in
                ClosedCandle(
                    symbol: bar.symbol,
                    timeframe: timeframe,
                    openTime: bar.openTime,
                    open: bar.open,
                    high: bar.high,
                    low: bar.low,
                    close: bar.close,
                    payoutPct: nil,
                    payoutSource: .syntheticFallback
                )
            }
            .sorted { $0.openTime < $1.openTime }
    }

    /// Computes the optimal Quotex `offset` and backward step for a given timeframe.
    public static func paginationSpec(for timeframe: Timeframe) -> (offsetSeconds: Int, fallbackOffsetSeconds: Int, stepBackSeconds: Int) {
        switch timeframe {
        case .m1:
            return (3600, 3600, 2940)
        case .m5:
            return (15_000, 3600, 14_700)
        case .m30:
            return (90_000, 3600, 88_200)
        case .h1:
            return (180_000, 86_400, 176_400)
        }
    }

    /// Generates a deterministic 12-digit centisecond index for `history/load` requests.
    public static func centisecondIndex(now: Date = Date()) -> Int64 {
        Int64(now.timeIntervalSince1970 * 100.0)
    }

    /// Resamples verified closed M1 bars into a higher timeframe (`5m`, `30m`, `1h`) when broker history fallback is needed.
    public static func resampleFromM1(_ m1Bars: [ClosedCandle], to targetTimeframe: Timeframe) -> [ClosedCandle] {
        guard targetTimeframe != .m1, !m1Bars.isEmpty else { return m1Bars }
        let bucketSec = Double(targetTimeframe.rawValue)
        let grouped = Dictionary(grouping: m1Bars) { bar in
            floor(bar.openTime / bucketSec) * bucketSec
        }
        let requiredCount = targetTimeframe.rawValue / Timeframe.m1.rawValue
        var output: [ClosedCandle] = []
        for (bucketStart, slice) in grouped.sorted(by: { $0.key < $1.key }) {
            let sorted = slice.sorted { $0.openTime < $1.openTime }
            guard sorted.count >= max(1, requiredCount - 1),
                  let first = sorted.first,
                  let last = sorted.last else { continue }
            let high = sorted.map(\.high).max() ?? first.high
            let low = sorted.map(\.low).min() ?? first.low
            output.append(ClosedCandle(
                symbol: first.symbol,
                timeframe: targetTimeframe,
                openTime: bucketStart,
                open: first.open,
                high: high,
                low: low,
                close: last.close,
                payoutPct: last.payoutPct,
                payoutSource: .syntheticFallback
            ))
        }
        return output
    }

    /// Requests missing history chunks only if GRDB holds < 220 bars and outbound market-data frames are permitted.
    public func triggerFallbackIfNeeded(
        symbol: String,
        timeframe: Timeframe,
        existingClosedCount: Int,
        oldestTimestamp: TimeInterval,
        socketActor: QuotexSocketActor,
        config: ProtocolConfig
    ) async {
        guard existingClosedCount < Self.targetClosedBars else { return }
        guard config.enableExperimentalMarketDataSubscriptions || config.enableExperimentalBackgroundRelay else {
            return
        }
        guard activeWorkers < maxConcurrentWorkers else { return }

        activeWorkers += 1
        defer { activeWorkers = max(0, activeWorkers - 1) }

        let spec = Self.paginationSpec(for: timeframe)
        let idx = Self.centisecondIndex()
        let key = "\(symbol)|\(idx)"
        pendingIndices[key] = (symbol, timeframe)

        await socketActor.requestHistoryChunk(
            symbol: symbol,
            period: timeframe.rawValue,
            offset: spec.offsetSeconds,
            endTime: oldestTimestamp,
            index: idx,
            config: config
        )
    }
}
