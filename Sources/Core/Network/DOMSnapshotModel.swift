import Foundation

public enum DOMAccountMode: String, Sendable, Codable, Equatable, Hashable {
    case demo
    case live
    case unknown
}

public struct DOMDealSummary: Sendable, Codable, Equatable, Identifiable {
    public var id: String { "\(asset)|\(direction ?? "none")|\(status)|\(resultText ?? "")" }
    public let asset: String
    public let direction: String?
    public let amount: Double?
    public let resultText: String?
    public let status: String

    public init(
        asset: String,
        direction: String? = nil,
        amount: Double? = nil,
        resultText: String? = nil,
        status: String = "unknown"
    ) {
        self.asset = asset
        self.direction = direction
        self.amount = amount
        self.resultText = resultText
        self.status = status
    }
}

public struct DOMMarketSnapshot: Sendable, Codable, Equatable {
    public let activeAssetName: String?
    public let normalizedSymbol: String?
    public let isOTC: Bool
    public let displayedPrice: Double?
    public let payoutPercent: Double?
    public let expiryText: String?
    public let expirySecondsRemaining: Int?
    public let chartTimeframeText: String?
    public let sentimentCallRatio: Double?
    public let accountMode: DOMAccountMode
    public let displayedBalance: Double?
    public let openTradesCount: Int
    public let recentDealsSummary: [DOMDealSummary]
    public let isMarketClosedBannerVisible: Bool
    public let isConnectionWarningVisible: Bool
    public let domTimestamp: TimeInterval
    public let selectorHealthScore: Double

    public init(
        activeAssetName: String?,
        normalizedSymbol: String?,
        isOTC: Bool,
        displayedPrice: Double?,
        payoutPercent: Double?,
        expiryText: String?,
        expirySecondsRemaining: Int?,
        chartTimeframeText: String?,
        sentimentCallRatio: Double?,
        accountMode: DOMAccountMode,
        displayedBalance: Double?,
        openTradesCount: Int,
        recentDealsSummary: [DOMDealSummary],
        isMarketClosedBannerVisible: Bool,
        isConnectionWarningVisible: Bool,
        domTimestamp: TimeInterval,
        selectorHealthScore: Double
    ) {
        self.activeAssetName = activeAssetName
        self.normalizedSymbol = normalizedSymbol
        self.isOTC = isOTC
        self.displayedPrice = displayedPrice
        self.payoutPercent = payoutPercent
        self.expiryText = expiryText
        self.expirySecondsRemaining = expirySecondsRemaining
        self.chartTimeframeText = chartTimeframeText
        self.sentimentCallRatio = sentimentCallRatio
        self.accountMode = accountMode
        self.displayedBalance = displayedBalance
        self.openTradesCount = openTradesCount
        self.recentDealsSummary = recentDealsSummary
        self.isMarketClosedBannerVisible = isMarketClosedBannerVisible
        self.isConnectionWarningVisible = isConnectionWarningVisible
        self.domTimestamp = domTimestamp
        self.selectorHealthScore = selectorHealthScore
    }

    public var marketKind: MarketKind { isOTC ? .otc : .live }
    public var isHealthy: Bool { selectorHealthScore >= 0.5 && !isConnectionWarningVisible && !isMarketClosedBannerVisible }
    public func ageSeconds(relativeTo nowEpoch: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval { max(0.0, nowEpoch - domTimestamp) }

    public static func from(dictionary: [String: Any]) -> DOMMarketSnapshot? {
        guard JSONSerialization.isValidJSONObject(dictionary),
              let data = try? JSONSerialization.data(withJSONObject: dictionary) else {
            return decodeFallback(dictionary)
        }
        if let decoded = try? JSONDecoder().decode(DOMMarketSnapshot.self, from: data) {
            return decoded
        }
        return decodeFallback(dictionary)
    }

    private static func decodeFallback(_ dict: [String: Any]) -> DOMMarketSnapshot? {
        let ts = asDouble(dict["domTimestamp"]) ?? Date().timeIntervalSince1970
        let modeRaw = (dict["accountMode"] as? String)?.lowercased() ?? "unknown"
        let mode = DOMAccountMode(rawValue: modeRaw) ?? .unknown

        var deals: [DOMDealSummary] = []
        if let rawDeals = dict["recentDealsSummary"] as? [[String: Any]] {
            for item in rawDeals {
                if let asset = item["asset"] as? String, !asset.isEmpty {
                    deals.append(DOMDealSummary(
                        asset: asset,
                        direction: item["direction"] as? String,
                        amount: asDouble(item["amount"]),
                        resultText: item["resultText"] as? String,
                        status: (item["status"] as? String) ?? "unknown"
                    ))
                }
            }
        }

        return DOMMarketSnapshot(
            activeAssetName: dict["activeAssetName"] as? String,
            normalizedSymbol: dict["normalizedSymbol"] as? String,
            isOTC: (dict["isOTC"] as? Bool) ?? false,
            displayedPrice: asDouble(dict["displayedPrice"]),
            payoutPercent: asDouble(dict["payoutPercent"]),
            expiryText: dict["expiryText"] as? String,
            expirySecondsRemaining: asInt(dict["expirySecondsRemaining"]),
            chartTimeframeText: dict["chartTimeframeText"] as? String,
            sentimentCallRatio: asDouble(dict["sentimentCallRatio"]),
            accountMode: mode,
            displayedBalance: asDouble(dict["displayedBalance"]),
            openTradesCount: asInt(dict["openTradesCount"]) ?? 0,
            recentDealsSummary: deals,
            isMarketClosedBannerVisible: (dict["isMarketClosedBannerVisible"] as? Bool) ?? false,
            isConnectionWarningVisible: (dict["isConnectionWarningVisible"] as? Bool) ?? false,
            domTimestamp: ts,
            selectorHealthScore: min(max(asDouble(dict["selectorHealthScore"]) ?? 0.0, 0.0), 1.0)
        )
    }

    private static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double, d.isFinite { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
        if let s = value as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite { return Int(d.rounded()) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }
}

public enum DOMValidationSeverity: String, Sendable, Codable, Equatable {
    case info, warning, critical
}

public enum DOMDivergenceCode: String, Sendable, Codable, Equatable {
    case staleSnapshot, lowSelectorHealth, marketClosedBanner, connectionWarning
    case symbolMismatch, priceDivergence, payoutDivergence, expiryMismatch, accountModeMismatch
}

public struct DOMValidationWarning: Sendable, Codable, Equatable, Identifiable {
    public var id: String { "\(code.rawValue)|\(severity.rawValue)" }
    public let code: DOMDivergenceCode
    public let severity: DOMValidationSeverity
    public let message: String
    public let penalty: Int

    public init(code: DOMDivergenceCode, severity: DOMValidationSeverity, message: String, penalty: Int) {
        self.code = code
        self.severity = severity
        self.message = message
        self.penalty = penalty
    }
}

public struct DOMValidationResult: Sendable, Codable, Equatable {
    public let confirmationScore: Int
    public let warnings: [DOMValidationWarning]
    public let symbolMatches: Bool?
    public let priceDeltaBps: Double?
    public let payoutDeltaPct: Double?
    public let expiryDeltaSeconds: Int?
    public let validatedAt: TimeInterval

    public init(
        confirmationScore: Int,
        warnings: [DOMValidationWarning],
        symbolMatches: Bool?,
        priceDeltaBps: Double?,
        payoutDeltaPct: Double?,
        expiryDeltaSeconds: Int?,
        validatedAt: TimeInterval
    ) {
        self.confirmationScore = min(max(confirmationScore, 0), 100)
        self.warnings = warnings
        self.symbolMatches = symbolMatches
        self.priceDeltaBps = priceDeltaBps
        self.payoutDeltaPct = payoutDeltaPct
        self.expiryDeltaSeconds = expiryDeltaSeconds
        self.validatedAt = validatedAt
    }

    public var hasCriticalWarning: Bool { warnings.contains { $0.severity == .critical } }
    public var hasBlockingDivergence: Bool { hasCriticalWarning }
    public var isConfirmed: Bool { confirmationScore >= 70 && !hasCriticalWarning }
}

public struct DOMCrossValidator: Sendable {
    public struct Tolerances: Sendable, Equatable {
        public let maxSnapshotAgeSeconds: TimeInterval
        public let minSelectorHealthScore: Double
        public let priceWarningBps: Double
        public let priceCriticalBps: Double
        public let payoutWarningDeltaPct: Double
        public let payoutCriticalDeltaPct: Double
        public let expiryWarningDeltaSeconds: Int
        public let expiryCriticalDeltaSeconds: Int

        public init(
            maxSnapshotAgeSeconds: TimeInterval = 15.0,
            minSelectorHealthScore: Double = 0.40,
            priceWarningBps: Double = 5.0,
            priceCriticalBps: Double = 25.0,
            payoutWarningDeltaPct: Double = 2.0,
            payoutCriticalDeltaPct: Double = 5.0,
            expiryWarningDeltaSeconds: Int = 5,
            expiryCriticalDeltaSeconds: Int = 15
        ) {
            self.maxSnapshotAgeSeconds = maxSnapshotAgeSeconds
            self.minSelectorHealthScore = minSelectorHealthScore
            self.priceWarningBps = priceWarningBps
            self.priceCriticalBps = priceCriticalBps
            self.payoutWarningDeltaPct = payoutWarningDeltaPct
            self.payoutCriticalDeltaPct = payoutCriticalDeltaPct
            self.expiryWarningDeltaSeconds = expiryWarningDeltaSeconds
            self.expiryCriticalDeltaSeconds = expiryCriticalDeltaSeconds
        }
    }

    public let tolerances: Tolerances
    public init(tolerances: Tolerances = Tolerances()) { self.tolerances = tolerances }

    public func validate(
        snapshot: DOMMarketSnapshot,
        activeChartSymbol: String?,
        latestTick: TickEvent?,
        instrument: InstrumentInfo?,
        signalExpiryHorizon: ExpiryHorizon? = nil,
        signalExpiryEpoch: TimeInterval? = nil,
        expectedIsDemo: Bool? = nil,
        nowEpoch: TimeInterval = Date().timeIntervalSince1970
    ) -> DOMValidationResult {
        var score = 100
        var warnings: [DOMValidationWarning] = []

        func addWarning(_ code: DOMDivergenceCode, _ severity: DOMValidationSeverity, _ message: String, penalty: Int) {
            score -= penalty
            warnings.append(DOMValidationWarning(code: code, severity: severity, message: message, penalty: penalty))
        }

        if snapshot.isMarketClosedBannerVisible {
            addWarning(.marketClosedBanner, .critical, "Quotex DOM displays a market-closed banner.", penalty: 40)
        }
        if snapshot.isConnectionWarningVisible {
            addWarning(.connectionWarning, .critical, "Quotex DOM displays a connection/reconnect warning.", penalty: 35)
        }

        let age = snapshot.ageSeconds(relativeTo: nowEpoch)
        if age > tolerances.maxSnapshotAgeSeconds {
            addWarning(.staleSnapshot, .warning, String(format: "DOM snapshot is stale (%.1fs old).", age), penalty: 15)
        }
        if snapshot.selectorHealthScore < tolerances.minSelectorHealthScore {
            addWarning(.lowSelectorHealth, .warning, String(format: "Low DOM selector health (%.0f%%).", snapshot.selectorHealthScore * 100.0), penalty: 10)
        }

        var symbolMatches: Bool? = nil
        if let domSym = snapshot.normalizedSymbol, let expectedSym = activeChartSymbol, !domSym.isEmpty, !expectedSym.isEmpty {
            let match = Self.canonicalizeSymbol(domSym) == Self.canonicalizeSymbol(expectedSym)
            symbolMatches = match
            if !match {
                addWarning(.symbolMismatch, .critical, "DOM active asset (\(domSym)) differs from active chart symbol (\(expectedSym)).", penalty: 30)
            }
        }

        var priceDeltaBps: Double? = nil
        if let domPrice = snapshot.displayedPrice, let wsPrice = latestTick?.price, domPrice > 0, wsPrice > 0 {
            let bps = abs(domPrice - wsPrice) / wsPrice * 10_000.0
            priceDeltaBps = bps
            if bps > tolerances.priceCriticalBps {
                addWarning(.priceDivergence, .critical, String(format: "DOM price (%.5f) diverges from WS tick (%.5f) by %.1f bps.", domPrice, wsPrice, bps), penalty: 25)
            } else if bps > tolerances.priceWarningBps {
                addWarning(.priceDivergence, .warning, String(format: "Minor DOM vs WS price lag (%.1f bps).", bps), penalty: 10)
            }
        }

        var payoutDeltaPct: Double? = nil
        if let domPayout = snapshot.payoutPercent, let info = instrument {
            let expectedPayout = (signalExpiryHorizon?.usesTurboPayout ?? true) ? info.turboPayoutPct : info.standardPayoutPct
            let delta = abs(domPayout - expectedPayout)
            payoutDeltaPct = delta
            if delta > tolerances.payoutCriticalDeltaPct {
                addWarning(.payoutDivergence, .critical, String(format: "DOM payout (%.0f%%) diverges from instruments/list (%.0f%%).", domPayout, expectedPayout), penalty: 18)
            } else if delta > tolerances.payoutWarningDeltaPct {
                addWarning(.payoutDivergence, .warning, String(format: "DOM payout (%.0f%%) differs slightly from instruments/list (%.0f%%).", domPayout, expectedPayout), penalty: 8)
            }
        }

        var expiryDeltaSeconds: Int? = nil
        if let domExpirySec = snapshot.expirySecondsRemaining {
            let expectedRemaining: Int?
            if let targetEpoch = signalExpiryEpoch, targetEpoch > 0 {
                expectedRemaining = max(0, Int((targetEpoch - nowEpoch).rounded()))
            } else if let horizon = signalExpiryHorizon {
                expectedRemaining = horizon.rawValue
            } else {
                expectedRemaining = nil
            }
            if let expected = expectedRemaining {
                let delta = abs(domExpirySec - expected)
                expiryDeltaSeconds = delta
                if delta > tolerances.expiryCriticalDeltaSeconds {
                    addWarning(.expiryMismatch, .critical, "DOM expiry timer (\(domExpirySec)s) mismatches signal expiry (\(expected)s) by \(delta)s.", penalty: 25)
                } else if delta > tolerances.expiryWarningDeltaSeconds {
                    addWarning(.expiryMismatch, .warning, "DOM expiry timer drifts from signal expiry by \(delta)s.", penalty: 10)
                }
            }
        }

        if let expectedDemo = expectedIsDemo, snapshot.accountMode != .unknown {
            let domIsDemo = (snapshot.accountMode == .demo)
            if domIsDemo != expectedDemo {
                addWarning(.accountModeMismatch, .warning, "DOM account mode (\(snapshot.accountMode.rawValue)) differs from WebSocket mode (\(expectedDemo ? "demo" : "live")).", penalty: 15)
            }
        }

        return DOMValidationResult(
            confirmationScore: min(max(score, 0), 100),
            warnings: warnings,
            symbolMatches: symbolMatches,
            priceDeltaBps: priceDeltaBps,
            payoutDeltaPct: payoutDeltaPct,
            expiryDeltaSeconds: expiryDeltaSeconds,
            validatedAt: nowEpoch
        )
    }

    private static func canonicalizeSymbol(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isOTC = lower.contains("otc")
        let stripped = lower
            .replacingOccurrences(of: "(otc)", with: "")
            .replacingOccurrences(of: "_otc", with: "")
            .replacingOccurrences(of: "otc", with: "")
            .filter { $0.isLetter || $0.isNumber }
        return isOTC ? "\(stripped)_otc" : stripped
    }
}
