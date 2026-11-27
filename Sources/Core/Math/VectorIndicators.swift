import Foundation
import Accelerate

public struct BollingerReading: Sendable, Equatable {
    public let middle: Double
    public let upper: Double
    public let lower: Double
    public let stdDev: Double
}

public struct StochasticReading: Sendable, Equatable {
    public let k: Double
    public let d: Double
}

public struct EWMAVolatilityReading: Sendable, Equatable {
    public let currentSigma: Double
    public let percentile120: Double
    public let dojiCountLast4: Int
    public let isPinRiskBlocked: Bool
}

/// Strictly causal, Accelerate (`vDSP`) vectorized technical & volatility indicators.
/// All functions guard against `NaN`, `Inf`, non-positive `log` inputs, and zero division.
public enum VectorIndicators {
    private static let eps = 1e-12

    public static func sanitize(_ value: Double, fallback: Double = 0.0) -> Double {
        value.isFinite ? value : fallback
    }

    public static func logReturns(closes: ContiguousArray<Double>) -> ContiguousArray<Double> {
        guard closes.count >= 2 else { return [] }
        var out = ContiguousArray<Double>()
        out.reserveCapacity(closes.count - 1)
        for i in 1..<closes.count {
            let prev = closes[i - 1]
            let curr = closes[i]
            if prev > eps && curr > eps && prev.isFinite && curr.isFinite {
                out.append(log(curr / prev))
            } else {
                out.append(0.0)
            }
        }
        return out
    }

    /// Causal Exponential Moving Average series (same length as input).
    public static func emaSeries(values: ContiguousArray<Double>, period: Int) -> ContiguousArray<Double> {
        guard !values.isEmpty else { return [] }
        let p = max(1, period)
        let alpha = 2.0 / Double(p + 1)
        var out = ContiguousArray<Double>(repeating: 0.0, count: values.count)
        out[0] = sanitize(values[0])
        for i in 1..<values.count {
            let v = sanitize(values[i], fallback: out[i - 1])
            out[i] = alpha * v + (1.0 - alpha) * out[i - 1]
        }
        return out
    }

    /// Causal Wilder ATR(14) series.
    public static func atrSeries(candles: [ClosedCandle], period: Int = 14) -> ContiguousArray<Double> {
        guard !candles.isEmpty else { return [] }
        let p = max(1, period)
        var tr = ContiguousArray<Double>(repeating: 0.0, count: candles.count)
        tr[0] = max(0.0, sanitize(candles[0].high - candles[0].low))
        for i in 1..<candles.count {
            let hl = abs(candles[i].high - candles[i].low)
            let hc = abs(candles[i].high - candles[i - 1].close)
            let lc = abs(candles[i].low - candles[i - 1].close)
            tr[i] = max(0.0, sanitize(max(hl, max(hc, lc))))
        }

        var atr = ContiguousArray<Double>(repeating: 0.0, count: candles.count)
        let seedCount = min(p, candles.count)
        var sum = 0.0
        for i in 0..<seedCount {
            sum += tr[i]
            atr[i] = sum / Double(i + 1)
        }
        if candles.count > p {
            for i in p..<candles.count {
                atr[i] = ((atr[i - 1] * Double(p - 1)) + tr[i]) / Double(p)
            }
        }
        return atr
    }

    /// Causal Wilder RSI series.
    public static func rsiSeries(closes: ContiguousArray<Double>, period: Int) -> ContiguousArray<Double> {
        guard !closes.isEmpty else { return [] }
        let p = max(1, period)
        var out = ContiguousArray<Double>(repeating: 50.0, count: closes.count)
        guard closes.count > 1 else { return out }

        var avgGain = 0.0
        var avgLoss = 0.0
        let initEnd = min(p, closes.count - 1)
        for i in 1...initEnd {
            let diff = sanitize(closes[i] - closes[i - 1])
            if diff > 0 { avgGain += diff } else { avgLoss += -diff }
        }
        avgGain /= Double(max(1, initEnd))
        avgLoss /= Double(max(1, initEnd))

        func computeRSI(_ g: Double, _ l: Double) -> Double {
            if l <= eps { return g <= eps ? 50.0 : 100.0 }
            let rs = g / l
            return sanitize(100.0 - (100.0 / (1.0 + rs)), fallback: 50.0)
        }

        out[initEnd] = computeRSI(avgGain, avgLoss)
        if closes.count > p + 1 {
            for i in (p + 1)..<closes.count {
                let diff = sanitize(closes[i] - closes[i - 1])
                let gain = max(diff, 0.0)
                let loss = max(-diff, 0.0)
                avgGain = ((avgGain * Double(p - 1)) + gain) / Double(p)
                avgLoss = ((avgLoss * Double(p - 1)) + loss) / Double(p)
                out[i] = computeRSI(avgGain, avgLoss)
            }
        }
        return out
    }

    /// Causal Bollinger Bands at the final index of `closes` (or any explicit `endIndex`).
    public static func bollingerBand(
        closes: ContiguousArray<Double>,
        endIndex: Int? = nil,
        period: Int = 20,
        multiplier: Double = 2.0
    ) -> BollingerReading? {
        let idx = endIndex ?? (closes.count - 1)
        guard idx >= period - 1, idx < closes.count, period >= 2 else { return nil }
        let start = idx - period + 1
        let slice = Array(closes[start...idx])

        var mean = 0.0
        vDSP_meanvD(slice, 1, &mean, vDSP_Length(period))
        var negMean = -mean
        var centered = [Double](repeating: 0.0, count: period)
        vDSP_vsaddD(slice, 1, &negMean, &centered, 1, vDSP_Length(period))
        var sumSq = 0.0
        vDSP_svesqD(centered, 1, &sumSq, vDSP_Length(period))
        let stdDev = sqrt(max(sumSq / Double(period), 0.0))

        return BollingerReading(
            middle: sanitize(mean),
            upper: sanitize(mean + multiplier * stdDev),
            lower: sanitize(mean - multiplier * stdDev),
            stdDev: sanitize(stdDev)
        )
    }

    /// Causal Stochastic(kPeriod, kSmooth, dSmooth) at the end of `candles`.
    public static func stochasticSeries(
        candles: [ClosedCandle],
        kPeriod: Int = 5,
        kSmooth: Int = 3,
        dSmooth: Int = 3
    ) -> [StochasticReading] {
        guard !candles.isEmpty else { return [] }
        var rawK = ContiguousArray<Double>(repeating: 50.0, count: candles.count)
        for i in 0..<candles.count {
            let start = max(0, i - kPeriod + 1)
            var hh = -Double.greatestFiniteMagnitude
            var ll = Double.greatestFiniteMagnitude
            for j in start...i {
                if candles[j].high > hh { hh = candles[j].high }
                if candles[j].low < ll { ll = candles[j].low }
            }
            let denom = hh - ll
            rawK[i] = denom > eps ? sanitize(((candles[i].close - ll) / denom) * 100.0, fallback: 50.0) : 50.0
        }

        let smoothK = smaSeries(values: rawK, period: kSmooth)
        let smoothD = smaSeries(values: smoothK, period: dSmooth)
        return (0..<candles.count).map { StochasticReading(k: smoothK[$0], d: smoothD[$0]) }
    }

    public static func smaSeries(values: ContiguousArray<Double>, period: Int) -> ContiguousArray<Double> {
        guard !values.isEmpty else { return [] }
        let p = max(1, period)
        var out = ContiguousArray<Double>(repeating: 0.0, count: values.count)
        var runningSum = 0.0
        for i in 0..<values.count {
            runningSum += sanitize(values[i])
            if i >= p {
                runningSum -= sanitize(values[i - p])
                out[i] = runningSum / Double(p)
            } else {
                out[i] = runningSum / Double(i + 1)
            }
        }
        return out
    }

    /// Causal incremental EWMA volatility + Pin-Risk Kill-Switch.
    /// Seeded strictly from the first 20 log returns; never peeks ahead.
    public static func ewmaVolatilityAndPinRisk(
        candles: [ClosedCandle],
        timeframe: Timeframe
    ) -> EWMAVolatilityReading {
        guard candles.count >= 22 else {
            return EWMAVolatilityReading(currentSigma: 0.0, percentile120: 0.0, dojiCountLast4: 0, isPinRiskBlocked: true)
        }
        let closes = ContiguousArray(candles.map(\.close))
        let returns = logReturns(closes: closes)
        let lambda = timeframe.ewmaLambda

        let seedWindow = min(20, returns.count)
        let seedSlice = Array(returns[0..<seedWindow])
        var seedMean = 0.0
        vDSP_meanvD(seedSlice, 1, &seedMean, vDSP_Length(seedWindow))
        var seedVar = 0.0
        for r in seedSlice {
            let d = r - seedMean
            seedVar += d * d
        }
        seedVar = max(seedVar / Double(max(1, seedWindow - 1)), eps * eps)

        var sigmaSeries = ContiguousArray<Double>()
        sigmaSeries.reserveCapacity(returns.count)
        var sigma2 = seedVar
        for i in 0..<returns.count {
            if i >= seedWindow {
                let prevR = returns[i - 1]
                sigma2 = max(lambda * sigma2 + (1.0 - lambda) * (prevR * prevR), 0.0)
            }
            sigmaSeries.append(sqrt(max(sigma2, 0.0)))
        }

        let currentSigma = sanitize(sigmaSeries.last ?? 0.0)
        let windowCount = min(120, sigmaSeries.count)
        let recent = sigmaSeries[(sigmaSeries.count - windowCount)...]
        var leCount = 0
        for s in recent where s <= currentSigma + eps {
            leCount += 1
        }
        let percentile = Double(leCount) / Double(max(1, windowCount))

        // Pin-Risk Doji cluster: >= 3 of last 4 closed bars are doji
        let last4 = candles.suffix(4)
        var dojiCount = 0
        for c in last4 {
            let body = abs(c.close - c.open)
            let range = max(c.high - c.low, eps)
            if body <= 0.20 * range {
                dojiCount += 1
            }
        }

        let isBlocked = (percentile < 0.25) || (dojiCount >= 3)
        return EWMAVolatilityReading(
            currentSigma: currentSigma,
            percentile120: sanitize(percentile),
            dojiCountLast4: dojiCount,
            isPinRiskBlocked: isBlocked
        )
    }

    /// Causal OLS Linear Regression slope and R^2 over the last `period` values.
    public static func linearRegressionR2(values: ContiguousArray<Double>, period: Int) -> (slope: Double, r2: Double) {
        guard values.count >= period, period >= 3 else { return (0.0, 0.0) }
        let start = values.count - period
        let n = Double(period)
        let meanX = (n - 1.0) * 0.5
        var meanY = 0.0
        for i in 0..<period { meanY += sanitize(values[start + i]) }
        meanY /= n

        var sxx = 0.0
        var syy = 0.0
        var sxy = 0.0
        for i in 0..<period {
            let dx = Double(i) - meanX
            let dy = sanitize(values[start + i]) - meanY
            sxx += dx * dx
            syy += dy * dy
            sxy += dx * dy
        }
        guard sxx > eps, syy > eps else { return (0.0, 0.0) }
        let slope = sxy / sxx
        let r2 = min(max((sxy * sxy) / (sxx * syy), 0.0), 1.0)
        return (sanitize(slope), sanitize(r2))
    }

    /// Vectorized Pearson correlation between two equal-length log-return arrays using `vDSP`.
    public static func pearsonCorrelation(_ a: ContiguousArray<Double>, _ b: ContiguousArray<Double>) -> Double {
        let n = min(a.count, b.count)
        guard n >= 5 else { return 0.0 }
        let sliceA = Array(a.suffix(n))
        let sliceB = Array(b.suffix(n))

        var meanA = 0.0
        var meanB = 0.0
        vDSP_meanvD(sliceA, 1, &meanA, vDSP_Length(n))
        vDSP_meanvD(sliceB, 1, &meanB, vDSP_Length(n))

        var negA = -meanA
        var negB = -meanB
        var devA = [Double](repeating: 0.0, count: n)
        var devB = [Double](repeating: 0.0, count: n)
        vDSP_vsaddD(sliceA, 1, &negA, &devA, 1, vDSP_Length(n))
        vDSP_vsaddD(sliceB, 1, &negB, &devB, 1, vDSP_Length(n))

        var dot = 0.0
        var sumSqA = 0.0
        var sumSqB = 0.0
        vDSP_dotprD(devA, 1, devB, 1, &dot, vDSP_Length(n))
        vDSP_svesqD(devA, 1, &sumSqA, vDSP_Length(n))
        vDSP_svesqD(devB, 1, &sumSqB, vDSP_Length(n))

        let denom = sqrt(max(sumSqA * sumSqB, 0.0))
        guard denom > eps else { return 0.0 }
        return min(max(sanitize(dot / denom), -1.0), 1.0)
    }
}
