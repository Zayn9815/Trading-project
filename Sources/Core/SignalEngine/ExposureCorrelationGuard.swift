import Foundation

public struct ExposureCorrelationGuard: ExposureGuarding {
    public static let trackedCurrencies: Set<String> = [
        "USD", "EUR", "GBP", "JPY", "CHF", "CAD", "AUD", "NZD", "XAU"
    ]

    public init() {}

    public func filterAndSelectWinners(
        candidates: [SignalCandidate],
        scanMode: ScanMode,
        activeOpenTrades: [(symbol: String, direction: TradeDirection)],
        recentLogReturns: [String: ContiguousArray<Double>],
        signalTimeframe: Timeframe,
        minRequiredEV: Double
    ) -> [SignalCandidate] {
        let eligible = candidates.filter { c in
            guard !c.regime.isPinRiskBlocked else { return false }
            guard c.regime.chop14 <= 61.8 else { return false }
            guard c.expectedValue >= minRequiredEV else { return false }
            if c.bucket.marketKind == .otc && c.toxicScore >= 65.0 { return false }
            guard !hasFactorConflict(candidateSymbol: c.bucket.symbol, candidateDirection: c.direction, openTrades: activeOpenTrades) else {
                return false
            }
            return true
        }

        guard !eligible.isEmpty else { return [] }

        let ranked = eligible.sorted { lhs, rhs in
            if lhs.rankScore == rhs.rankScore {
                return lhs.expectedValue > rhs.expectedValue
            }
            return lhs.rankScore > rhs.rankScore
        }

        if scanMode == .focus || signalTimeframe == .m1 {
            return [ranked[0]]
        }

        var winners: [SignalCandidate] = []
        for cand in ranked {
            var conflicts = false
            for chosen in winners {
                if sharesDirectionalCurrencyFactor(cand, chosen) {
                    conflicts = true
                    break
                }
                if let rA = recentLogReturns[cand.bucket.symbol],
                   let rB = recentLogReturns[chosen.bucket.symbol] {
                    let tailA = ContiguousArray(rA.suffix(60))
                    let tailB = ContiguousArray(rB.suffix(60))
                    let rho = VectorIndicators.pearsonCorrelation(tailA, tailB)
                    if (cand.direction.sign * chosen.direction.sign * rho) >= 0.65 {
                        conflicts = true
                        break
                    }
                }
            }
            if !conflicts {
                winners.append(cand)
            }
        }
        return winners
    }

    public static func currencyExposures(symbol: String, direction: TradeDirection) -> [String: Double] {
        let clean = symbol
            .replacingOccurrences(of: "_otc", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "_", with: "")
            .uppercased()
        guard clean.count >= 6 else { return [:] }
        let base = String(clean.prefix(3))
        let quote = String(clean.dropFirst(3).prefix(3))
        var map: [String: Double] = [:]
        if trackedCurrencies.contains(base) { map[base] = direction.sign }
        if trackedCurrencies.contains(quote) { map[quote] = -direction.sign }
        return map
    }

    private func hasFactorConflict(
        candidateSymbol: String,
        candidateDirection: TradeDirection,
        openTrades: [(symbol: String, direction: TradeDirection)]
    ) -> Bool {
        let candExp = Self.currencyExposures(symbol: candidateSymbol, direction: candidateDirection)
        for open in openTrades {
            if open.symbol == candidateSymbol { return true }
            let openExp = Self.currencyExposures(symbol: open.symbol, direction: open.direction)
            for (ccy, sign) in candExp {
                if let existingSign = openExp[ccy], existingSign == sign {
                    return true
                }
            }
        }
        return false
    }

    private func sharesDirectionalCurrencyFactor(_ a: SignalCandidate, _ b: SignalCandidate) -> Bool {
        if a.bucket.symbol == b.bucket.symbol { return true }
        let expA = Self.currencyExposures(symbol: a.bucket.symbol, direction: a.direction)
        let expB = Self.currencyExposures(symbol: b.bucket.symbol, direction: b.direction)
        for (ccy, sign) in expA {
            if let other = expB[ccy], other == sign {
                return true
            }
        }
        return false
    }
}
