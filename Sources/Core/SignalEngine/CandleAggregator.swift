import Foundation

public struct FormingCandle: Sendable, Equatable {
    public let symbol: String
    public let timeframe: Timeframe
    public let openTime: TimeInterval
    public var open: Double
    public var high: Double
    public var low: Double
    public var close: Double
    public var priceAtT0: Double?
    public var priceAtT05: Double?
    public var priceAtT10: Double?
    public var priceAtT20: Double?
    public var second55Price: Double?
    public var lastTickServerTime: TimeInterval
}

public struct AggregationResult: Sendable {
    public let closedCandles: [ClosedCandle]
    public let formingByTimeframe: [Timeframe: FormingCandle]
}

public actor CandleAggregator {
    public let symbol: String
    private var enabledTimeframes: Set<Timeframe>
    private var forming: [Timeframe: FormingCandle] = [:]
    private var closedBuffers: [Timeframe: [ClosedCandle]] = [:]
    private let maxBufferBars = 300
    private var lastTickMonotonicSec: Double?
    private var recentInterTickIntervals: [Double] = []
    private var isStopped = false

    public init(symbol: String, enabledTimeframes: Set<Timeframe> = [.m1, .m5]) {
        self.symbol = symbol
        self.enabledTimeframes = enabledTimeframes
    }

    public func updateEnabledTimeframes(_ timeframes: Set<Timeframe>) {
        enabledTimeframes = timeframes
        for tf in Timeframe.allCases where !timeframes.contains(tf) {
            forming.removeValue(forKey: tf)
            closedBuffers.removeValue(forKey: tf)
        }
    }

    public func stopAndClear() {
        isStopped = true
        enabledTimeframes.removeAll()
        forming.removeAll()
        closedBuffers.removeAll()
        recentInterTickIntervals.removeAll()
    }

    public func seedHistoricalBars(_ bars: [ClosedCandle], for timeframe: Timeframe) {
        guard !isStopped, enabledTimeframes.contains(timeframe) else { return }
        var byOpenTime: [TimeInterval: ClosedCandle] = [:]
        if let existing = closedBuffers[timeframe] {
            for bar in existing { byOpenTime[bar.openTime] = bar }
        }
        for bar in bars {
            byOpenTime[bar.openTime] = bar
        }
        let sorted = byOpenTime.values.sorted { $0.openTime < $1.openTime }
        closedBuffers[timeframe] = Array(sorted.suffix(maxBufferBars))
    }

    public func formingCandle(for timeframe: Timeframe) -> FormingCandle? {
        guard !isStopped, enabledTimeframes.contains(timeframe) else { return nil }
        return forming[timeframe]
    }

    public func closedBars(for timeframe: Timeframe) -> [ClosedCandle] {
        guard !isStopped, enabledTimeframes.contains(timeframe) else { return [] }
        return closedBuffers[timeframe] ?? []
    }

    public func tickJitterCV() -> Double {
        guard recentInterTickIntervals.count >= 5 else { return 0.0 }
        let n = Double(recentInterTickIntervals.count)
        let mean = recentInterTickIntervals.reduce(0, +) / n
        guard mean > 1e-6 else { return 0.0 }
        let variance = recentInterTickIntervals.reduce(0.0) { acc, v in
            let d = v - mean
            return acc + d * d
        } / n
        return sqrt(max(variance, 0.0)) / mean
    }

    public func ingestTick(
        _ tick: TickEvent,
        livePayoutPct: Double?,
        payoutSource: PayoutSource
    ) -> AggregationResult {
        guard !isStopped, tick.symbol == symbol, !enabledTimeframes.isEmpty else {
            return AggregationResult(closedCandles: [], formingByTimeframe: [:])
        }

        if let prevMono = lastTickMonotonicSec {
            let dt = tick.monotonicArrivalSec - prevMono
            if dt > 0 && dt < 30.0 {
                recentInterTickIntervals.append(dt)
                if recentInterTickIntervals.count > 60 {
                    recentInterTickIntervals.removeFirst(recentInterTickIntervals.count - 60)
                }
            }
        }
        lastTickMonotonicSec = tick.monotonicArrivalSec

        var newlyClosed: [ClosedCandle] = []

        for tf in enabledTimeframes {
            let dur = Double(tf.rawValue)
            let bucketStart = floor(tick.serverTimestamp / dur) * dur
            let elapsed = tick.serverTimestamp - bucketStart

            if var current = forming[tf] {
                if bucketStart > current.openTime {
                    let closed = ClosedCandle(
                        symbol: symbol,
                        timeframe: tf,
                        openTime: current.openTime,
                        open: current.open,
                        high: current.high,
                        low: current.low,
                        close: current.close,
                        payoutPct: livePayoutPct,
                        payoutSource: livePayoutPct != nil ? payoutSource : .syntheticFallback,
                        priceAtT0: current.priceAtT0,
                        priceAtT05: current.priceAtT05,
                        priceAtT10: current.priceAtT10,
                        priceAtT20: current.priceAtT20,
                        second55Price: current.second55Price
                    )
                    newlyClosed.append(closed)
                    var buf = closedBuffers[tf] ?? []
                    buf.append(closed)
                    if buf.count > maxBufferBars {
                        buf.removeFirst(buf.count - maxBufferBars)
                    }
                    closedBuffers[tf] = buf

                    var next = FormingCandle(
                        symbol: symbol,
                        timeframe: tf,
                        openTime: bucketStart,
                        open: tick.price,
                        high: tick.price,
                        low: tick.price,
                        close: tick.price,
                        priceAtT0: tick.price,
                        priceAtT05: nil,
                        priceAtT10: nil,
                        priceAtT20: nil,
                        second55Price: nil,
                        lastTickServerTime: tick.serverTimestamp
                    )
                    Self.recordCheckpoints(&next, elapsed: elapsed, price: tick.price, duration: dur)
                    forming[tf] = next
                } else if bucketStart == current.openTime {
                    guard tick.serverTimestamp >= current.lastTickServerTime else { continue }
                    current.high = max(current.high, tick.price)
                    current.low = min(current.low, tick.price)
                    current.close = tick.price
                    current.lastTickServerTime = tick.serverTimestamp
                    Self.recordCheckpoints(&current, elapsed: elapsed, price: tick.price, duration: dur)
                    forming[tf] = current
                }
            } else {
                var initBar = FormingCandle(
                    symbol: symbol,
                    timeframe: tf,
                    openTime: bucketStart,
                    open: tick.price,
                    high: tick.price,
                    low: tick.price,
                    close: tick.price,
                    priceAtT0: elapsed <= 0.4 ? tick.price : nil,
                    priceAtT05: nil,
                    priceAtT10: nil,
                    priceAtT20: nil,
                    second55Price: nil,
                    lastTickServerTime: tick.serverTimestamp
                )
                Self.recordCheckpoints(&initBar, elapsed: elapsed, price: tick.price, duration: dur)
                forming[tf] = initBar
            }
        }

        return AggregationResult(closedCandles: newlyClosed, formingByTimeframe: forming)
    }

    private static func recordCheckpoints(_ bar: inout FormingCandle, elapsed: Double, price: Double, duration: Double) {
        if bar.priceAtT0 == nil && elapsed >= 0.0 && elapsed <= 0.49 { bar.priceAtT0 = price }
        if bar.priceAtT05 == nil && elapsed >= 0.5 && elapsed < 1.0 { bar.priceAtT05 = price }
        if bar.priceAtT10 == nil && elapsed >= 1.0 && elapsed < 2.0 { bar.priceAtT10 = price }
        if bar.priceAtT20 == nil && elapsed >= 2.0 && elapsed < 3.5 { bar.priceAtT20 = price }
        if duration == 60.0 && elapsed >= 55.0 && elapsed < 57.0 && bar.second55Price == nil { bar.second55Price = price }
    }
}
