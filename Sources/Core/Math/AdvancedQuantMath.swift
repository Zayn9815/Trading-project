import Foundation
import Accelerate

public struct EntropyReading: Sendable, Equatable {
    public let permutationEntropy: Double
    public let shannonReturnEntropy: Double
    public let combinedEntropy: Double
    public let predictabilityIndex: Double
    public let isChaosBlocked: Bool
}

public struct Kalman3StateReading: Sendable, Equatable {
    public let level: Double
    public let velocity: Double
    public let acceleration: Double
    public let innovationZ: Double
    public let residualZ: Double
    public let velocityZ: Double
    public let accelerationZ: Double
    public let isInflectingUp: Bool
    public let isInflectingDown: Bool
}

public struct RangeVolatilityReading: Sendable, Equatable {
    public let parkinsonSigma: Double
    public let garmanKlassSigma: Double
    public let garchSigma: Double
    public let garchOmega: Double
    public let ewmaSigma: Double
    public let volExpansionRatio: Double
    public let gkToParkinsonRatio: Double
    public let isVolExpanding: Bool
    public let isVolCompressing: Bool
    public var volatilityExpansionRatio: Double { volExpansionRatio }
}

public enum SerialCorrelationBias: String, Sendable, Codable, Equatable {
    case trending, meanReverting, randomWalk
}

public struct AutocorrelationReading: Sendable, Equatable {
    public let lags: [Double]
    public let acf1: Double
    public let ljungBoxQ: Double
    public let ljungBoxPValue: Double
    public let isStatisticallyNonRandom: Bool
    public let serialBias: SerialCorrelationBias
}

public struct KeltnerChannelReading: Sendable, Equatable {
    public let middle: Double; public let upper: Double; public let lower: Double; public let atr: Double; public let width: Double
}

public struct SqueezeReading: Sendable, Equatable {
    public let squeezeRatio: Double; public let isSqueezeActive: Bool; public let squeezeMomentum: Double; public let bbWidth: Double; public let kcWidth: Double
}

public struct MACDReading: Sendable, Equatable {
    public let macdLine: Double; public let signalLine: Double; public let histogram: Double; public let histogramDelta: Double; public let normalizedHistogram: Double
}

public struct ADXReading: Sendable, Equatable {
    public let adx: Double; public let plusDI: Double; public let minusDI: Double; public let directionalBias: Double; public let isStrongTrend: Bool
}

public struct DonchianReading: Sendable, Equatable {
    public let upper: Double; public let lower: Double; public let middle: Double; public let width: Double; public let position: Double
}

public struct VWAPProxyReading: Sendable, Equatable {
    public let vwap: Double; public let stdDev: Double; public let upper1Sigma: Double; public let lower1Sigma: Double
    public let upper2Sigma: Double; public let lower2Sigma: Double; public let zScore: Double
}

public struct QuantMathSnapshot: Sendable, Equatable {
    public let sampleCount: Int
    public let entropy: EntropyReading
    public let kalman3: Kalman3StateReading
    public let volatility: RangeVolatilityReading
    public let autocorrelation: AutocorrelationReading
    public let keltner: KeltnerChannelReading
    public let squeeze: SqueezeReading
    public let macd: MACDReading
    public let adx: ADXReading
    public let donchian: DonchianReading
    public let vwapProxy: VWAPProxyReading
    public let compositeDirectionalZ: Double
    public let quantEdgeScore: Double
    public let isChaosBlocked: Bool
    public var rangeVolatility: RangeVolatilityReading { volatility }
}

public enum AdvancedQuantMath {
    private static let eps = 1e-12

    public static func evaluateSnapshot(candles: [ClosedCandle], timeframe: Timeframe) -> QuantMathSnapshot {
        let closes = ContiguousArray(candles.map(\.close))
        let returns = VectorIndicators.logReturns(closes: closes)
        let entropy = computeEntropy(closes: closes, returns: returns)
        let kalman3 = runCausalKalman3State(closes: closes)
        let vol = computeRangeVolatilityAndGARCH(candles: candles, returns: returns, timeframe: timeframe)
        let acf = computeAutocorrelationAndLjungBox(returns: returns)
        let kc = computeKeltnerChannel(candles: candles)
        let sq = computeBollingerKeltnerSqueeze(candles: candles, closes: closes, keltner: kc)
        let macd = computeMACD(closes: closes, atr: kc.atr)
        let adx = computeADX(candles: candles)
        let donchian = computeDonchianChannel(candles: candles)
        let vwap = computeRollingVWAPProxy(candles: candles)
        let compZ = computeCompositeDirectionalZ(kalman: kalman3, macd: macd, adx: adx, vwap: vwap, squeeze: sq)
        let edge = computeQuantEdgeScore(entropy: entropy, kalman: kalman3, vol: vol, acf: acf, adx: adx, compositeZ: compZ)

        return QuantMathSnapshot(
            sampleCount: candles.count, entropy: entropy, kalman3: kalman3, volatility: vol,
            autocorrelation: acf, keltner: kc, squeeze: sq, macd: macd, adx: adx, donchian: donchian,
            vwapProxy: vwap, compositeDirectionalZ: compZ, quantEdgeScore: edge, isChaosBlocked: entropy.isChaosBlocked
        )
    }

    public static func permutationEntropy(values: ContiguousArray<Double>, order: Int = 3, delay: Int = 1) -> Double {
        let m = max(2, min(order, 5)), tau = max(1, delay)
        let n = values.count
        let windowCount = n - (m - 1) * tau
        guard windowCount >= 6 else { return 1.0 }
        var counts: [Int: Int] = [:]
        var valid = 0
        for i in 0..<windowCount {
            var pattern: [(Double, Int)] = []
            pattern.reserveCapacity(m)
            var ok = true
            for k in 0..<m {
                let v = values[i + k * tau]
                if !v.isFinite { ok = false; break }
                pattern.append((v, k))
            }
            guard ok else { continue }
            pattern.sort { lhs, rhs in lhs.0 != rhs.0 ? lhs.0 < rhs.0 : lhs.1 < rhs.1 }
            var code = 0
            for item in pattern { code = code * m + item.1 }
            counts[code, default: 0] += 1
            valid += 1
        }
        guard valid > 0 else { return 1.0 }
        var h = 0.0
        for (_, c) in counts where c > 0 {
            let p = Double(c) / Double(valid)
            h -= p * log(p)
        }
        var fact = 1.0
        for k in 2...m { fact *= Double(k) }
        let maxH = log(fact)
        guard maxH > eps else { return 1.0 }
        return min(max(VectorIndicators.sanitize(h / maxH, fallback: 1.0), 0.0), 1.0)
    }

    public static func shannonReturnEntropy(returns: ContiguousArray<Double>, bins: Int = 8) -> Double {
        let clean = returns.filter(\.isFinite)
        guard clean.count >= 12, bins >= 2 else { return 1.0 }
        guard let lo = clean.min(), let hi = clean.max(), (hi - lo) > eps else { return 0.0 }
        var hist = [Int](repeating: 0, count: bins)
        let span = hi - lo
        for r in clean {
            let idx = min(bins - 1, max(0, Int(((r - lo) / span) * Double(bins))))
            hist[idx] += 1
        }
        var h = 0.0
        let total = Double(clean.count)
        for c in hist where c > 0 {
            let p = Double(c) / total
            h -= p * log(p)
        }
        return min(max(VectorIndicators.sanitize(h / log(Double(bins)), fallback: 1.0), 0.0), 1.0)
    }

    public static func computeEntropy(closes: ContiguousArray<Double>, returns: ContiguousArray<Double>) -> EntropyReading {
        let pe = permutationEntropy(values: ContiguousArray(closes.suffix(120)), order: 3, delay: 1)
        let se = shannonReturnEntropy(returns: ContiguousArray(returns.suffix(120)), bins: 8)
        let combined = min(max(0.65 * pe + 0.35 * se, 0.0), 1.0)
        return EntropyReading(permutationEntropy: pe, shannonReturnEntropy: se, combinedEntropy: combined, predictabilityIndex: 1.0 - combined, isChaosBlocked: pe > 0.92)
    }

    public static func runCausalKalman3State(closes: ContiguousArray<Double>) -> Kalman3StateReading {
        guard closes.count >= 5 else {
            let last = VectorIndicators.sanitize(closes.last ?? 0.0)
            return Kalman3StateReading(level: last, velocity: 0, acceleration: 0, innovationZ: 0, residualZ: 0, velocityZ: 0, accelerationZ: 0, isInflectingUp: false, isInflectingDown: false)
        }
        var x = VectorIndicators.sanitize(closes[0])
        var v = 0.0, a = 0.0
        var alpha = 0.25, beta = 0.08, gamma = 0.02
        var residuals: [Double] = []
        var velocities: [Double] = []
        var accels: [Double] = []
        residuals.reserveCapacity(closes.count)
        for i in 1..<closes.count {
            let y = VectorIndicators.sanitize(closes[i], fallback: x)
            let pred = x + v + 0.5 * a
            let innov = y - pred
            x = pred + alpha * innov
            v = v + a + beta * innov
            a = a + gamma * innov
            residuals.append(innov)
            velocities.append(v)
            accels.append(a)
        }
        let rStd = stdDev(Array(residuals.suffix(50)))
        let vStd = stdDev(Array(velocities.suffix(50)))
        let aStd = stdDev(Array(accels.suffix(50)))
        let lastInnov = residuals.last ?? 0.0
        let lastPrice = VectorIndicators.sanitize(closes.last ?? x)
        let innovZ = rStd > eps ? VectorIndicators.sanitize(lastInnov / rStd) : 0.0
        let residZ = rStd > eps ? VectorIndicators.sanitize((lastPrice - x) / rStd) : 0.0
        let velZ = vStd > eps ? VectorIndicators.sanitize(v / vStd) : 0.0
        let accZ = aStd > eps ? VectorIndicators.sanitize(a / aStd) : 0.0
        return Kalman3StateReading(level: x, velocity: v, acceleration: a, innovationZ: innovZ, residualZ: residZ, velocityZ: velZ, accelerationZ: accZ, isInflectingUp: v > 0 && a > 0, isInflectingDown: v < 0 && a < 0)
    }

    public static func parkinsonVolatility(candles: [ClosedCandle], window: Int = 20) -> Double {
        let slice = Array(candles.suffix(max(2, window)))
        guard slice.count >= 2 else { return 0.0 }
        var sumSq = 0.0, valid = 0
        for c in slice where c.high > eps && c.low > eps && c.high >= c.low && c.high.isFinite && c.low.isFinite {
            let r = log(c.high / c.low)
            sumSq += r * r
            valid += 1
        }
        guard valid > 0 else { return 0.0 }
        return VectorIndicators.sanitize(sqrt(max(sumSq / (4.0 * Double(valid) * log(2.0)), 0.0)))
    }

    public static func garmanKlassVolatility(candles: [ClosedCandle], window: Int = 20) -> Double {
        let slice = Array(candles.suffix(max(2, window)))
        guard slice.count >= 2 else { return 0.0 }
        let coeff = 2.0 * log(2.0) - 1.0
        var acc = 0.0, valid = 0
        for c in slice where c.open > eps && c.high > eps && c.low > eps && c.close > eps && c.high >= c.low {
            let hl = log(c.high / c.low)
            let co = log(c.close / c.open)
            acc += 0.5 * hl * hl - coeff * co * co
            valid += 1
        }
        guard valid > 0 else { return 0.0 }
        return VectorIndicators.sanitize(sqrt(max(acc / Double(valid), 0.0)))
    }

    public static func causalGARCH11(returns: ContiguousArray<Double>, alpha: Double = 0.08, beta: Double = 0.88) -> (sigma: Double, omega: Double) {
        let clean = returns.filter(\.isFinite)
        guard clean.count >= 5 else { return (0.0, 0.0) }
        let mean = clean.reduce(0, +) / Double(clean.count)
        let sampleVar = max(clean.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(clean.count), eps)
        let omega = max(sampleVar * max(1.0 - alpha - beta, 0.01), eps)
        var h = sampleVar
        for r in clean {
            let e = r - mean
            h = omega + alpha * e * e + beta * h
        }
        return (VectorIndicators.sanitize(sqrt(max(h, 0.0))), omega)
    }

    public static func computeRangeVolatilityAndGARCH(candles: [ClosedCandle], returns: ContiguousArray<Double>, timeframe: Timeframe) -> RangeVolatilityReading {
        let pk = parkinsonVolatility(candles: candles, window: 20)
        let gk = garmanKlassVolatility(candles: candles, window: 20)
        let (garch, omega) = causalGARCH11(returns: returns)
        let ewma = VectorIndicators.ewmaVolatilityAndPinRisk(candles: candles, timeframe: timeframe).currentSigma
        let ratio = ewma > eps ? VectorIndicators.sanitize(garch / ewma, fallback: 1.0) : 1.0
        let gkPk = pk > eps ? VectorIndicators.sanitize(gk / pk, fallback: 1.0) : 1.0
        return RangeVolatilityReading(parkinsonSigma: pk, garmanKlassSigma: gk, garchSigma: garch, garchOmega: omega, ewmaSigma: ewma, volExpansionRatio: ratio, gkToParkinsonRatio: gkPk, isVolExpanding: ratio > 1.25, isVolCompressing: ratio < 0.78)
    }

    public static func computeAutocorrelationAndLjungBox(returns: ContiguousArray<Double>, maxLag: Int = 5) -> AutocorrelationReading {
        let clean = Array(returns.suffix(120)).filter(\.isFinite)
        let n = clean.count
        guard n > maxLag + 4 else {
            return AutocorrelationReading(lags: [Double](repeating: 0.0, count: maxLag), acf1: 0, ljungBoxQ: 0, ljungBoxPValue: 1, isStatisticallyNonRandom: false, serialBias: .randomWalk)
        }
        let mean = clean.reduce(0, +) / Double(n)
        let denom = clean.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) }
        guard denom > eps else {
            return AutocorrelationReading(lags: [Double](repeating: 0.0, count: maxLag), acf1: 0, ljungBoxQ: 0, ljungBoxPValue: 1, isStatisticallyNonRandom: false, serialBias: .randomWalk)
        }
        var lags: [Double] = []
        var q = 0.0
        for k in 1...maxLag {
            var num = 0.0
            for i in k..<n { num += (clean[i] - mean) * (clean[i - k] - mean) }
            let rk = VectorIndicators.sanitize(num / denom)
            lags.append(rk)
            q += (rk * rk) / Double(max(1, n - k))
        }
        q *= Double(n * (n + 2))
        let pVal = exp(-0.5 * max(0.0, q - Double(maxLag)))
        let acf1 = lags.first ?? 0.0
        let bias: SerialCorrelationBias = acf1 > 0.12 ? .trending : (acf1 < -0.12 ? .meanReverting : .randomWalk)
        return AutocorrelationReading(lags: lags, acf1: acf1, ljungBoxQ: q, ljungBoxPValue: min(max(pVal, 0.0), 1.0), isStatisticallyNonRandom: q > 11.07, serialBias: bias)
    }

    public static func computeKeltnerChannel(candles: [ClosedCandle], period: Int = 20, multiplier: Double = 1.5) -> KeltnerChannelReading {
        let closes = ContiguousArray(candles.map(\.close))
        let ema = VectorIndicators.emaSeries(values: closes, period: period)
        let atr = VectorIndicators.atrSeries(candles: candles, period: 14)
        let mid = ema.last ?? 0.0
        let a = atr.last ?? 0.0
        let up = mid + multiplier * a, lo = mid - multiplier * a
        return KeltnerChannelReading(middle: mid, upper: up, lower: lo, atr: a, width: max(0.0, up - lo))
    }

    public static func computeBollingerKeltnerSqueeze(candles: [ClosedCandle], closes: ContiguousArray<Double>, keltner: KeltnerChannelReading) -> SqueezeReading {
        guard let bb = VectorIndicators.bollingerBand(closes: closes, period: 20, multiplier: 2.0) else {
            return SqueezeReading(squeezeRatio: 1.0, isSqueezeActive: false, squeezeMomentum: 0, bbWidth: 0, kcWidth: keltner.width)
        }
        let bbW = max(0.0, bb.upper - bb.lower)
        let ratio = keltner.width > eps ? VectorIndicators.sanitize(bbW / keltner.width, fallback: 1.0) : 1.0
        let mom = (closes.last ?? bb.middle) - bb.middle
        return SqueezeReading(squeezeRatio: ratio, isSqueezeActive: bb.upper < keltner.upper && bb.lower > keltner.lower, squeezeMomentum: mom, bbWidth: bbW, kcWidth: keltner.width)
    }

    public static func computeMACD(closes: ContiguousArray<Double>, atr: Double) -> MACDReading {
        guard closes.count >= 26 else { return MACDReading(macdLine: 0, signalLine: 0, histogram: 0, histogramDelta: 0, normalizedHistogram: 0) }
        let e12 = VectorIndicators.emaSeries(values: closes, period: 12)
        let e26 = VectorIndicators.emaSeries(values: closes, period: 26)
        var macd = ContiguousArray<Double>(repeating: 0.0, count: closes.count)
        for i in 0..<closes.count { macd[i] = e12[i] - e26[i] }
        let sig = VectorIndicators.emaSeries(values: macd, period: 9)
        let n = closes.count
        let histNow = macd[n - 1] - sig[n - 1]
        let histPrev = macd[n - 2] - sig[n - 2]
        let norm = atr > eps ? VectorIndicators.sanitize(histNow / atr) : 0.0
        return MACDReading(macdLine: macd[n - 1], signalLine: sig[n - 1], histogram: histNow, histogramDelta: histNow - histPrev, normalizedHistogram: norm)
    }

    public static func computeADX(candles: [ClosedCandle], period: Int = 14) -> ADXReading {
        guard candles.count >= period + 2 else { return ADXReading(adx: 0, plusDI: 0, minusDI: 0, directionalBias: 0, isStrongTrend: false) }
        let atr = VectorIndicators.atrSeries(candles: candles, period: period)
        var pDM = 0.0, mDM = 0.0
        for i in (candles.count - period)..<candles.count {
            let up = candles[i].high - candles[i - 1].high
            let dn = candles[i - 1].low - candles[i].low
            if up > dn && up > 0 { pDM += up }
            if dn > up && dn > 0 { mDM += dn }
        }
        let a = max(atr.last ?? eps, eps) * Double(period)
        let pDI = min(100.0, (pDM / a) * 100.0)
        let mDI = min(100.0, (mDM / a) * 100.0)
        let dx = (pDI + mDI) > eps ? (abs(pDI - mDI) / (pDI + mDI)) * 100.0 : 0.0
        return ADXReading(adx: dx, plusDI: pDI, minusDI: mDI, directionalBias: (pDI - mDI) / 100.0, isStrongTrend: dx >= 25.0)
    }

    public static func computeDonchianChannel(candles: [ClosedCandle], period: Int = 20) -> DonchianReading {
        let slice = Array(candles.suffix(max(2, period)))
        guard let hi = slice.map(\.high).max(), let lo = slice.map(\.low).min(), hi >= lo else {
            return DonchianReading(upper: 0, lower: 0, middle: 0, width: 0, position: 0.5)
        }
        let w = max(hi - lo, eps), last = slice.last?.close ?? ((hi + lo) * 0.5)
        return DonchianReading(upper: hi, lower: lo, middle: (hi + lo) * 0.5, width: w, position: min(max((last - lo) / w, 0.0), 1.0))
    }

    public static func computeRollingVWAPProxy(candles: [ClosedCandle], window: Int = 20) -> VWAPProxyReading {
        let slice = Array(candles.suffix(max(2, window)))
        guard !slice.isEmpty else { return VWAPProxyReading(vwap: 0, stdDev: 0, upper1Sigma: 0, lower1Sigma: 0, upper2Sigma: 0, lower2Sigma: 0, zScore: 0) }
        let tps = slice.map { ($0.high + $0.low + $0.close) / 3.0 }
        let weights = slice.map { max($0.high - $0.low, eps) }
        let wSum = weights.reduce(0, +)
        let vwap = zip(tps, weights).reduce(0.0) { $0 + $1.0 * $1.1 } / max(wSum, eps)
        let variance = zip(tps, weights).reduce(0.0) { $0 + $1.1 * ($1.0 - vwap) * ($1.0 - vwap) } / max(wSum, eps)
        let sd = sqrt(max(variance, 0.0))
        let last = slice.last?.close ?? vwap
        let z = sd > eps ? VectorIndicators.sanitize((last - vwap) / sd) : 0.0
        return VWAPProxyReading(vwap: vwap, stdDev: sd, upper1Sigma: vwap + sd, lower1Sigma: vwap - sd, upper2Sigma: vwap + 2 * sd, lower2Sigma: vwap - 2 * sd, zScore: z)
    }

    public static func logit(_ probability: Double) -> Double {
        let p = min(max(probability, 1e-6), 1.0 - 1e-6)
        return log(p / (1.0 - p))
    }

    public static func sigmoid(_ x: Double) -> Double {
        1.0 / (1.0 + exp(-min(max(x, -20.0), 20.0)))
    }

    public static func kellyFractionWithRuinCap(winProb: Double, payoutDecimal: Double, maxFraction: Double = 0.02) -> Double {
        guard payoutDecimal > eps else { return 0.0 }
        let raw = (winProb * payoutDecimal - (1.0 - winProb)) / payoutDecimal
        return min(max(raw * 0.25, 0.0), maxFraction)
    }

    public static func computeCompositeDirectionalZ(kalman: Kalman3StateReading, macd: MACDReading, adx: ADXReading, vwap: VWAPProxyReading, squeeze: SqueezeReading) -> Double {
        VectorIndicators.sanitize(0.35 * kalman.velocityZ + 0.20 * kalman.accelerationZ + 0.20 * macd.normalizedHistogram + 0.15 * adx.directionalBias * 2.0 + 0.10 * vwap.zScore)
    }

    public static func computeQuantEdgeScore(entropy: EntropyReading, kalman: Kalman3StateReading, vol: RangeVolatilityReading, acf: AutocorrelationReading, adx: ADXReading, compositeZ: Double) -> Double {
        var score = 50.0 + (entropy.predictabilityIndex * 25.0)
        if acf.isStatisticallyNonRandom { score += 10.0 }
        if adx.isStrongTrend { score += 8.0 }
        if vol.isVolExpanding { score += 4.0 }
        score += min(10.0, abs(compositeZ) * 3.0)
        if entropy.isChaosBlocked { score = min(score, 25.0) }
        return min(max(VectorIndicators.sanitize(score, fallback: 50.0), 0.0), 100.0)
    }

    private static func stdDev(_ xs: [Double]) -> Double {
        guard xs.count >= 2 else { return 0.0 }
        let m = xs.reduce(0, +) / Double(xs.count)
        let v = xs.reduce(0.0) { $0 + ($1 - m) * ($1 - m) } / Double(xs.count)
        return sqrt(max(v, 0.0))
    }
}
