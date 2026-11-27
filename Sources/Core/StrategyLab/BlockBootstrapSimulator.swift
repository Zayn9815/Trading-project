import Foundation

/// Deterministic seeded `Xoshiro256StarStar` PRNG for reproducible Stationary Block Bootstrap runs.
public struct Xoshiro256StarStar: Sendable {
    private var state: (UInt64, UInt64, UInt64, UInt64)

    public init(seed: UInt64) {
        var z = seed == 0 ? 0x9E3779B97F4A7C15 : seed
        func nextSplitMix() -> UInt64 {
            z &+= 0x9E3779B97F4A7C15
            var x = z
            x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9
            x = (x ^ (x >> 27)) &* 0x94D049BB133111EB
            return x ^ (x >> 31)
        }
        self.state = (nextSplitMix(), nextSplitMix(), nextSplitMix(), nextSplitMix())
    }

    public mutating func nextUInt64() -> UInt64 {
        let result = rotl(state.1 &* 5, 7) &* 9
        let t = state.1 << 17
        state.2 ^= state.0
        state.3 ^= state.1
        state.1 ^= state.2
        state.0 ^= state.3
        state.2 ^= t
        state.3 = rotl(state.3, 45)
        return result
    }

    public mutating func nextUnitDouble() -> Double {
        Double(nextUInt64() >> 11) * (1.0 / Double(1 << 53))
    }

    private func rotl(_ x: UInt64, _ k: Int) -> UInt64 {
        (x << k) | (x >> (64 - k))
    }
}

public struct BootstrapRiskSummary: Sendable, Equatable {
    public let p50MDD: Double
    public let p95MDD: Double
    public let p99MDD: Double
    public let p99MaxLossStreak: Int
    public let probabilityDD20Pct: Double
}

/// Politis-Romano Stationary Block Bootstrap simulator (10,000 paths x 250 trades, geometric block length L = 6...10).
public enum BlockBootstrapSimulator {
    public static func simulate(
        tradeReturns: [Double],
        paths: Int = 10_000,
        tradesPerPath: Int = 250,
        meanBlockLength: Double = 8.0,
        seed: UInt64 = 42
    ) -> BootstrapRiskSummary {
        guard !tradeReturns.isEmpty, paths > 0, tradesPerPath > 0 else {
            return BootstrapRiskSummary(p50MDD: 1.0, p95MDD: 1.0, p99MDD: 1.0, p99MaxLossStreak: tradesPerPath, probabilityDD20Pct: 1.0)
        }

        let n = tradeReturns.count
        let clampedL = min(max(meanBlockLength, 1.0), 30.0)
        let pNewBlock = 1.0 / clampedL
        var rng = Xoshiro256StarStar(seed: seed)

        var mdds = [Double](repeating: 0.0, count: paths)
        var maxStreaks = [Int](repeating: 0, count: paths)
        var dd20Hits = 0

        for pathIdx in 0..<paths {
            var equity = 1.0
            var peak = 1.0
            var maxDD = 0.0
            var streak = 0
            var maxStreak = 0
            var cursor = Int(rng.nextUInt64() % UInt64(n))

            for _ in 0..<tradesPerPath {
                if rng.nextUnitDouble() < pNewBlock {
                    cursor = Int(rng.nextUInt64() % UInt64(n))
                } else {
                    cursor = (cursor + 1) % n
                }
                let r = tradeReturns[cursor]
                equity = max(0.0001, equity * (1.0 + r))
                if equity > peak { peak = equity }
                let dd = (peak - equity) / peak
                if dd > maxDD { maxDD = dd }
                if r < 0 {
                    streak += 1
                    if streak > maxStreak { maxStreak = streak }
                } else {
                    streak = 0
                }
            }
            mdds[pathIdx] = maxDD
            maxStreaks[pathIdx] = maxStreak
            if maxDD >= 0.20 { dd20Hits += 1 }
        }

        mdds.sort()
        maxStreaks.sort()

        func percentile(_ arr: [Double], _ p: Double) -> Double {
            let idx = min(arr.count - 1, max(0, Int(floor(p * Double(arr.count - 1)))))
            return arr[idx]
        }
        let p99StreakIdx = min(maxStreaks.count - 1, max(0, Int(floor(0.99 * Double(maxStreaks.count - 1)))))

        return BootstrapRiskSummary(
            p50MDD: percentile(mdds, 0.50),
            p95MDD: percentile(mdds, 0.95),
            p99MDD: percentile(mdds, 0.99),
            p99MaxLossStreak: maxStreaks[p99StreakIdx],
            probabilityDD20Pct: Double(dd20Hits) / Double(paths)
        )
    }
}
