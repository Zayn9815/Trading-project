import Foundation

public struct CalibrationResult: Sendable, Equatable {
    public let breakEvenProb: Double
    public let priorProb: Double
    public let posteriorMean: Double
    public let posteriorSE: Double
    public let calibratedWinProb: Double
    public let expectedValue: Double
}

/// Beta-Binomial shrinkage calibration, Wilson 95% CI, exact one-sided binomial p-value,
/// and pooled Holm-Bonferroni FWER (`alpha = 0.05`).
public enum StatisticalCalibration {
    public static let shrinkageKappa: Double = 30.0
    public static let labShrinkageK: Double = 30.0
    public static let zLower80: Double = 0.8416
    public static let zWilson95: Double = 1.959963984540054

    public static func breakEvenProbability(payoutDecimal: Double) -> Double {
        let b = max(payoutDecimal, 0.01)
        return 1.0 / (1.0 + b)
    }

    public static func calibrate(_ input: CalibrationInput) -> CalibrationResult {
        let b = max(input.payoutDecimal, 0.01)
        let pBE = breakEvenProbability(payoutDecimal: b)

        let pPrior: Double
        if let labWR = input.labOOSWinRate, labWR.isFinite, input.labOOSTrades > 0 {
            let nEff = Double(min(input.labOOSTrades, 50))
            pPrior = (nEff * min(max(labWR, 0.0), 1.0) + labShrinkageK * pBE) / (nEff + labShrinkageK)
        } else {
            pPrior = pBE
        }

        let alpha0 = shrinkageKappa * pPrior
        let beta0 = shrinkageKappa * (1.0 - pPrior)
        let nForward = Double(max(0, input.forwardNonTie))
        let wForward = Double(min(max(0, input.forwardWins), max(0, input.forwardNonTie)))

        let total = alpha0 + beta0 + nForward
        let pPost = (alpha0 + wForward) / max(total, 1e-9)
        let sePost = sqrt(max(pPost * (1.0 - pPost) / (total + 1.0), 0.0))
        let calibrated = min(max(pPost - zLower80 * sePost, 0.0), 1.0)
        let ev = calibrated * b - (1.0 - calibrated)

        return CalibrationResult(
            breakEvenProb: pBE,
            priorProb: pPrior,
            posteriorMean: pPost,
            posteriorSE: sePost,
            calibratedWinProb: calibrated,
            expectedValue: ev
        )
    }

    public static func wilson95Interval(wins: Int, total: Int) -> (lower: Double, upper: Double) {
        guard total > 0 else { return (0.0, 1.0) }
        let n = Double(total)
        let k = Double(min(max(0, wins), total))
        let p = k / n
        let z2 = zWilson95 * zWilson95
        let denom = 1.0 + z2 / n
        let center = (p + z2 / (2.0 * n)) / denom
        let margin = (zWilson95 * sqrt((p * (1.0 - p) + z2 / (4.0 * n)) / n)) / denom
        return (max(0.0, center - margin), min(1.0, center + margin))
    }

    /// Exact one-sided upper-tail binomial p-value `P(X >= wins | n, p0)` computed in log-space via `lgamma`.
    public static func exactOneSidedBinomialPValue(wins: Int, total: Int, nullProb p0: Double) -> Double {
        guard total > 0 else { return 1.0 }
        let kMin = min(max(0, wins), total)
        if kMin == 0 { return 1.0 }
        let p = min(max(p0, 1e-9), 1.0 - 1e-9)
        let logP = log(p)
        let logQ = log(1.0 - p)
        let logFactN = logGamma(Double(total + 1))

        var sum = 0.0
        for k in kMin...total {
            let logChoose = logFactN - logGamma(Double(k + 1)) - logGamma(Double(total - k + 1))
            let logProb = logChoose + Double(k) * logP + Double(total - k) * logQ
            sum += exp(logProb)
        }
        return min(max(sum, 0.0), 1.0)
    }

    /// Pooled Holm-Bonferroni FWER step-down procedure across all `M` evaluated buckets (never dropping failed buckets).
    public static func holmBonferroniAdjustedSignificance(
        pValuesByKey: [PooledStrategyKey: Double],
        alpha: Double = 0.05
    ) -> [PooledStrategyKey: Bool] {
        let m = pValuesByKey.count
        guard m > 0 else { return [:] }
        let sorted = pValuesByKey.sorted { $0.value < $1.value }
        var result: [PooledStrategyKey: Bool] = [:]
        var rejectedSoFar = true

        for (rankIndex, entry) in sorted.enumerated() {
            let threshold = alpha / Double(m - rankIndex)
            if rejectedSoFar && entry.value <= threshold {
                result[entry.key] = true
            } else {
                rejectedSoFar = false
                result[entry.key] = false
            }
        }
        return result
    }

    /// Exact two-proportion z-test two-sided p-value (used for OTC Flat vs. In-Trade L5R Forensics).
    public static func twoProportionZTestPValue(k1: Int, n1: Int, k2: Int, n2: Int) -> Double {
        guard n1 > 0, n2 > 0 else { return 1.0 }
        let p1 = Double(k1) / Double(n1)
        let p2 = Double(k2) / Double(n2)
        let pooled = Double(k1 + k2) / Double(n1 + n2)
        let se = sqrt(max(pooled * (1.0 - pooled) * (1.0 / Double(n1) + 1.0 / Double(n2)), 0.0))
        guard se > 1e-12 else { return 1.0 }
        let z = abs(p1 - p2) / se
        return min(max(erfc(z / sqrt(2.0)), 0.0), 1.0)
    }
}


/// Unambiguous `lgamma` wrapper (Darwin overlays expose both Double and tuple-returning overloads).
@inline(__always)
private func logGamma(_ x: Double) -> Double {
    let result: Double = lgamma(x)
    return result
}
