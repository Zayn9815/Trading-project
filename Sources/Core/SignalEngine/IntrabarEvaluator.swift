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

    public init() {}

    public static func maxEntryWindowSeconds(for timeframe: Timeframe) -> Double {
        Double(timeframe.rawValue) * 0.20
    }

    public func reset(symbol: String? = nil) {
        if let symbol {
            states = states.filter { $0.key.symbol != symbol }
        } else {
            states.removeAll()
        }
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
        guard !isCutoffLocked else {
            states.removeValue(forKey: DebounceKey(symbol: symbol, timeframe: timeframe))
            return nil
        }

        let elapsed = nowServerEpoch - forming.openTime
        let maxWindow = Self.maxEntryWindowSeconds(for: timeframe)
        guard elapsed >= 0.0 && elapsed <= maxWindow else {
            states.removeValue(forKey: DebounceKey(symbol: symbol, timeframe: timeframe))
            return nil
        }

        let key = DebounceKey(symbol: symbol, timeframe: timeframe)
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

        if st.direction == dir {
            st.consecutiveCount += 1
        } else {
            st.direction = dir
            st.consecutiveCount = 1
        }
        states[key] = st

        if st.consecutiveCount >= 3 {
            st.consecutiveCount = 0
            st.direction = nil
            states[key] = st
            return dir
        }
        return nil
    }
}
