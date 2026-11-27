import Foundation
import Accelerate

/// Strictly causal Market Regime Classifier:
/// - Generalized Variogram Hurst `H(2)`
/// - Exact finite-sample Lo-MacKinlay heteroscedasticity-robust `VR(4)` & `Z*(4)`
/// - Dreiss Choppiness Index `CHOP(14)`
/// - Causal 2-state linear Kalman Filter + 50-bar OLS Ornstein-Uhlenbeck AR(1) Half-Life
public enum RegimeClassifier {
    private static let eps = 1e-12

    /// Evaluates full regime snapshot strictly from `candles` (minimum 200 closed bars for non-chop classification).
    public static func evaluate(
        candles: [ClosedCandle],
        timeframe: Timeframe,
        marketKind: MarketKind
    ) -> RegimeSnapshot {
        let nowEpoch = candles.last?.openTime ?? 0
        let session = classifyUTCSession(epoch: nowEpoch)
        let ewma = VectorIndicators.ewmaVolatilityAndPinRisk(candles: candles, timeframe: timeframe)
        let chop14 = computeChop14(candles: candles)

        let closes = ContiguousArray(candles.map(\.close))
        let kalman = runCausalKalman2State(closes: closes)
        let ou = estimateOUHalfLife50(deviations: kalman.deviations)

        guard candles.count >= 200 else {
            return RegimeSnapshot(
                regime: .chopOrRandomWalk,
                hurstH2: 0.5,
                varianceRatio4: 1.0,
                zStar4: 0.0,
                chop14: chop14,
                ewmaVolatility: ewma.currentSigma,
                ewmaVolPercentile120: ewma.percentile120,
                isPinRiskBlocked: true,
                kalmanLevel: kalman.level,
                kalmanVelocity: kalman.velocity,
                kalmanInnovationZ: kalman.innovationZ,
                ouGamma: ou.gamma,
                ouHalfLifeBars: ou.halfLifeBars,
                session: session,
                regimeWeight: 0.0
            )
        }

        let logPrices = ContiguousArray(closes.map { $0 > eps ? log($0) : 0.0 })
        let hurst = computeVariogramHurstH2(logPrices: logPrices)
        let (vr4, zStar4) = computeLoMacKinlayVR4(logPrices: logPrices)

        let zThreshold = (marketKind == .live) ? 1.65 : 1.50
        let regime: MarketRegime
        let weight: Double

        if chop14 > 61.8 || (hurst >= 0.45 && hurst <= 0.55) {
            regime = .chopOrRandomWalk
            weight = 0.0
        } else if hurst > 0.55 && zStar4 > zThreshold && chop14 < 50.0 {
            regime = .trending
            weight = chop14 < 38.2 ? 1.0 : 0.85
        } else if hurst < 0.45 && zStar4 < -zThreshold && chop14 <= 61.8 {
            regime = .meanReverting
            weight = 0.92
        } else {
            regime = .chopOrRandomWalk
            weight = 0.0
        }

        return RegimeSnapshot(
            regime: regime,
            hurstH2: hurst,
            varianceRatio4: vr4,
            zStar4: zStar4,
            chop14: chop14,
            ewmaVolatility: ewma.currentSigma,
            ewmaVolPercentile120: ewma.percentile120,
            isPinRiskBlocked: ewma.isPinRiskBlocked,
            kalmanLevel: kalman.level,
            kalmanVelocity: kalman.velocity,
            kalmanInnovationZ: kalman.innovationZ,
            ouGamma: ou.gamma,
            ouHalfLifeBars: ou.halfLifeBars,
            session: session,
            regimeWeight: weight
        )
    }

    /// Generalized Variogram Hurst `H(2)` over lags `tau = 1...16` using OLS slope of `log(V(tau))` vs `log(tau)`.
    public static func computeVariogramHurstH2(logPrices: ContiguousArray<Double>) -> Double {
        let window = min(logPrices.count, 200)
        guard window >= 32 else { return 0.5 }
        let start = logPrices.count - window
        let maxLag = min(16, window / 4)
        guard maxLag >= 4 else { return 0.5 }

        var xs: [Double] = []
        var ys: [Double] = []
        xs.reserveCapacity(maxLag)
        ys.reserveCapacity(maxLag)

        for tau in 1...maxLag {
            let count = window - tau
            var sumSq = 0.0
            for i in 0..<count {
                let d = logPrices[start + i + tau] - logPrices[start + i]
                sumSq += d * d
            }
            let variogram = sumSq / Double(count)
            if variogram > eps {
                xs.append(log(Double(tau)))
                ys.append(log(variogram))
            }
        }
        guard xs.count >= 3 else { return 0.5 }

        let n = Double(xs.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var sxx = 0.0
        var sxy = 0.0
        for i in 0..<xs.count {
            let dx = xs[i] - meanX
            sxx += dx * dx
            sxy += dx * (ys[i] - meanY)
        }
        guard sxx > eps else { return 0.5 }
        // V(tau) ~ tau^(2*H) => H = slope / 2
        let h = (sxy / sxx) * 0.5
        return min(max(VectorIndicators.sanitize(h, fallback: 0.5), 0.01), 0.99)
    }

    /// Exact finite-sample Lo-MacKinlay (1988) heteroscedasticity-robust `VR(q=4)` and `Z*(4)`.
    public static func computeLoMacKinlayVR4(logPrices: ContiguousArray<Double>) -> (vr4: Double, zStar4: Double) {
        let q = 4
        let window = min(logPrices.count, 200)
        guard window >= 24 else { return (1.0, 0.0) }
        let start = logPrices.count - window
        let nq = window - 1 // number of 1-period returns

        var r1 = [Double](repeating: 0.0, count: nq)
        for i in 0..<nq {
            r1[i] = logPrices[start + i + 1] - logPrices[start + i]
        }

        let mu = (logPrices[start + nq] - logPrices[start]) / Double(nq)

        // Unbiased 1-period variance sigma_a^2
        var sumSq1 = 0.0
        for i in 0..<nq {
            let d = r1[i] - mu
            sumSq1 += d * d
        }
        let sigmaA2 = sumSq1 / Double(max(1, nq - 1))
        guard sigmaA2 > eps else { return (1.0, 0.0) }

        // Overlapping q-period variance sigma_c^2 with finite-sample bias correction m
        var sumSqQ = 0.0
        for i in q...nq {
            let rq = logPrices[start + i] - logPrices[start + i - q]
            let d = rq - Double(q) * mu
            sumSqQ += d * d
        }
        let m = Double(q) * Double(nq - q + 1) * (1.0 - Double(q) / Double(nq))
        guard m > eps else { return (1.0, 0.0) }
        let sigmaC2 = sumSqQ / m
        let vr = sigmaC2 / sigmaA2

        // Heteroscedasticity-robust asymptotic variance theta(q)
        var theta = 0.0
        let denomDelta = sumSq1 * sumSq1
        if denomDelta > eps {
            for j in 1..<q {
                var num = 0.0
                for t in j..<nq {
                    let a = r1[t] - mu
                    let b = r1[t - j] - mu
                    num += (a * a) * (b * b)
                }
                let deltaJ = (Double(nq) * num) / denomDelta
                let weight = (2.0 * Double(q - j)) / Double(q)
                theta += (weight * weight) * deltaJ
            }
        }
        guard theta > eps else { return (VectorIndicators.sanitize(vr, fallback: 1.0), 0.0) }
        let zStar = (vr - 1.0) / sqrt(theta)
        return (VectorIndicators.sanitize(vr, fallback: 1.0), VectorIndicators.sanitize(zStar, fallback: 0.0))
    }

    /// Dreiss Choppiness Index `CHOP(14)`.
    public static func computeChop14(candles: [ClosedCandle], period: Int = 14) -> Double {
        guard candles.count >= period + 1 else { return 50.0 }
        let start = candles.count - period
        var trSum = 0.0
        var highestHigh = -Double.greatestFiniteMagnitude
        var lowestLow = Double.greatestFiniteMagnitude

        for i in start..<candles.count {
            let hl = abs(candles[i].high - candles[i].low)
            let hc = abs(candles[i].high - candles[i - 1].close)
            let lc = abs(candles[i].low - candles[i - 1].close)
            trSum += max(hl, max(hc, lc))
            if candles[i].high > highestHigh { highestHigh = candles[i].high }
            if candles[i].low < lowestLow { lowestLow = candles[i].low }
        }
        let range = highestHigh - lowestLow
        guard range > eps, trSum > eps else { return 100.0 }
        let ratio = trSum / range
        let chop = 100.0 * log10(max(ratio, 1.0)) / log10(Double(period))
        return min(max(VectorIndicators.sanitize(chop, fallback: 50.0), 0.0), 100.0)
    }

    /// Strictly causal 2-state linear Kalman Filter (state = [level, velocity]).
    public static func runCausalKalman2State(
        closes: ContiguousArray<Double>
    ) -> (level: Double, velocity: Double, innovationZ: Double, deviations: ContiguousArray<Double>) {
        guard let first = closes.first else {
            return (0.0, 0.0, 0.0, [])
        }
        var x0 = first // level
        var x1 = 0.0   // velocity

        // Covariance matrix P (2x2)
        var p00 = 1.0
        var p01 = 0.0
        var p10 = 0.0
        var p11 = 0.1

        // Process noise Q and measurement noise R scaled to price magnitude
        let scale = max(abs(first) * 0.001, 1e-5)
        let q00 = 0.02 * scale * scale
        let q11 = 0.002 * scale * scale
        let rMeas = 0.50 * scale * scale

        var deviations = ContiguousArray<Double>()
        deviations.reserveCapacity(closes.count)
        var lastInnovZ = 0.0

        for price in closes {
            // Predict: x_pred = F * x, F = [[1, 1], [0, 1]]
            let pred0 = x0 + x1
            let pred1 = x1

            let pp00 = p00 + p10 + p01 + p11 + q00
            let pp01 = p01 + p11
            let pp10 = p10 + p11
            let pp11 = p11 + q11

            // Update: H = [1, 0]
            let innovation = price - pred0
            let s = max(pp00 + rMeas, eps)
            let k0 = pp00 / s
            let k1 = pp10 / s

            x0 = pred0 + k0 * innovation
            x1 = pred1 + k1 * innovation

            p00 = (1.0 - k0) * pp00
            p01 = (1.0 - k0) * pp01
            p10 = pp10 - k1 * pp00
            p11 = pp11 - k1 * pp01

            lastInnovZ = VectorIndicators.sanitize(innovation / sqrt(s))
            deviations.append(VectorIndicators.sanitize(price - x0))
        }

        return (VectorIndicators.sanitize(x0), VectorIndicators.sanitize(x1), lastInnovZ, deviations)
    }

    /// Rolling 50-bar OLS Ornstein-Uhlenbeck AR(1): `delta_y_t = c + gamma * y_{t-1} + eps_t`.
    /// Valid mean-reversion requires `-1.0 < gamma < -0.10` and finite `halfLife = -log(2) / log(1 + gamma)`.
    public static func estimateOUHalfLife50(deviations: ContiguousArray<Double>) -> (gamma: Double?, halfLifeBars: Double?) {
        let lookback = 50
        guard deviations.count >= lookback + 1 else { return (nil, nil) }
        let start = deviations.count - lookback - 1

        var sumX = 0.0
        var sumY = 0.0
        for i in 0..<lookback {
            let x = deviations[start + i]
            let dy = deviations[start + i + 1] - x
            sumX += x
            sumY += dy
        }
        let n = Double(lookback)
        let meanX = sumX / n
        let meanY = sumY / n

        var sxx = 0.0
        var sxy = 0.0
        for i in 0..<lookback {
            let x = deviations[start + i]
            let dy = deviations[start + i + 1] - x
            let dx = x - meanX
            sxx += dx * dx
            sxy += dx * (dy - meanY)
        }
        guard sxx > eps else { return (nil, nil) }
        let gamma = sxy / sxx
        guard gamma.isFinite, gamma > -1.0, gamma < -0.10 else {
            return (gamma.isFinite ? gamma : nil, nil)
        }
        let onePlusGamma = 1.0 + gamma
        guard onePlusGamma > eps else { return (gamma, nil) }
        let halfLife = -log(2.0) / log(onePlusGamma)
        guard halfLife.isFinite, halfLife > 0 else { return (gamma, nil) }
        return (gamma, halfLife)
    }

    public static func classifyUTCSession(epoch: TimeInterval) -> TradingSession {
        guard epoch > 0 else { return .asian }
        let secOfDay = Int(epoch.truncatingRemainder(dividingBy: 86_400))
        let normalized = secOfDay < 0 ? secOfDay + 86_400 : secOfDay
        let minuteOfDay = normalized / 60

        // 21:55 - 22:10 UTC daily FX rollover blackout
        if minuteOfDay >= (21 * 60 + 55) && minuteOfDay <= (22 * 60 + 10) {
            return .rolloverBlackout
        }
        let hour = minuteOfDay / 60
        switch hour {
        case 0..<7: return .asian
        case 7..<12: return .london
        case 12..<17: return .londonNYOverlap
        default: return .lateNY
        }
    }
}
