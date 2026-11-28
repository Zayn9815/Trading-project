import Foundation

public actor IntrabarEvaluator {
    private struct DebounceKey: Hashable {
        let symbol: String
        let timeframe: Timeframe
    }

    private struct DebounceState {
        var lastEvalMonotonicSec: Double
        var direction: TradeDirection?
        var consecutiveCount: Int
        var candleOpenTime: TimeInterval
    }

    private var states: [DebounceKey: DebounceState] = [:]
    private var firedCandleOpenTime: [DebounceKey: TimeInterval] = [:]
    private var lockedDirection: [DebounceKey: TradeDirection] = [:]

    public init() {}

    public static func maxEntryWindowSeconds(for timeframe: Timeframe) -> Double {
        Double(timeframe.rawValue) * 0.20
    }

    public func reset(symbol: String? = nil) {
        if let symbol {
            states = states.filter { $0.key.symbol != symbol }
            firedCandleOpenTime = firedCandleOpenTime.filter { $0.key.symbol != symbol }
            lockedDirection = lockedDirection.filter { $0.key.symbol != symbol }
        } else {
            states.removeAll()
            firedCandleOpenTime.removeAll()
            lockedDirection.removeAll()
        }
    }

    public func hasFired(symbol: String, timeframe: Timeframe, candleOpenTime: TimeInterval) -> Bool {
        let key = DebounceKey(symbol: symbol, timeframe: timeframe)
        return firedCandleOpenTime[key] == candleOpenTime
    }

    public func currentLockedDirection(symbol: String, timeframe: Timeframe, candleOpenTime: TimeInterval) -> TradeDirection? {
        let key = DebounceKey(symbol: symbol, timeframe: timeframe)
        guard firedCandleOpenTime[key] == candleOpenTime else { return nil }
        return lockedDirection[key]
    }

    public func evaluateTick(
        symbol: String,
        timeframe: Timeframe,
        forming: FormingCandle,
        nowServerEpoch: TimeInterval,
        nowMonotonicSec: Double,
        isCutoffLocked: Bool,
        proposedDirection: TradeDirection?
    ) -> TradeDirection? {
        guard EntryMode.currentCandle.isAllowed(for: timeframe) else { return nil }

        let key = DebounceKey(symbol: symbol, timeframe: timeframe)

        if firedCandleOpenTime[key] == forming.openTime {
            return nil
        }

        if let prevFiredOpen = firedCandleOpenTime[key], prevFiredOpen != forming.openTime {
            firedCandleOpenTime.removeValue(forKey: key)
            lockedDirection.removeValue(forKey: key)
        }

        guard !isCutoffLocked else {
            states.removeValue(forKey: key)
            return nil
        }

        let elapsed = nowServerEpoch - forming.openTime
        let maxWindow = Self.maxEntryWindowSeconds(for: timeframe)
        guard elapsed >= 0.0 && elapsed <= maxWindow else {
            states.removeValue(forKey: key)
            return nil
        }

        var st = states[key] ?? DebounceState(
            lastEvalMonotonicSec: -10.0,
            direction: nil,
            consecutiveCount: 0,
            candleOpenTime: forming.openTime
        )

        if st.candleOpenTime != forming.openTime {
            st = DebounceState(
                lastEvalMonotonicSec: -10.0,
                direction: nil,
                consecutiveCount: 0,
                candleOpenTime: forming.openTime
            )
            lockedDirection.removeValue(forKey: key)
        }

        guard (nowMonotonicSec - st.lastEvalMonotonicSec) >= 0.95 else {
            return nil
        }
        st.lastEvalMonotonicSec = nowMonotonicSec

        guard let dir = proposedDirection else {
            st.direction = nil
            st.consecutiveCount = 0
            states[key] = st
            return nil
        }

        if let locked = lockedDirection[key], locked != dir {
            st.consecutiveCount = 0
            states[key] = st
            return nil
        }

        if st.direction == dir {
            st.consecutiveCount += 1
        } else {
            st.direction = dir
            st.consecutiveCount = 1
        }
        states[key] = st

        if st.consecutiveCount >= 3 {
            firedCandleOpenTime[key] = forming.openTime
            lockedDirection[key] = dir
            st.consecutiveCount = 0
            states[key] = st
            return dir
        }

        return nil
    }
}
