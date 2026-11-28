import Foundation

public enum ManualScanVerdict: Sendable, Equatable, Codable {
    case call
    case put
    case noTrade(reasons: [String])

    public var headlineLabel: String {
        switch self {
        case .call: return "CALL"
        case .put: return "PUT"
        case .noTrade: return "WAIT"
        }
    }

    public var isActionable: Bool {
        switch self {
        case .call, .put: return true
        case .noTrade: return false
        }
    }

    public var noTradeReasons: [String] {
        switch self {
        case .noTrade(let reasons): return reasons
        case .call, .put: return []
        }
    }
}

public struct ManualScanMathSummary: Sendable, Equatable, Codable {
    public let entropy: Double
    public let hurst: Double
    public let kalmanVelocity: Double
    public let kalmanAcceleration: Double
    public let ouHalfLifeBars: Double?
    public let garchVolRatio: Double

    public init(entropy: Double, hurst: Double, kalmanVelocity: Double, kalmanAcceleration: Double, ouHalfLifeBars: Double?, garchVolRatio: Double) {
        self.entropy = entropy
        self.hurst = hurst
        self.kalmanVelocity = kalmanVelocity
        self.kalmanAcceleration = kalmanAcceleration
        self.ouHalfLifeBars = ouHalfLifeBars
        self.garchVolRatio = garchVolRatio
    }
}

public struct ManualScanPsychologySummary: Sendable, Equatable, Codable {
    public let psychologyScore: Double
    public let herdTrapPct: Double
    public let roundNumberStatus: String
    public let sessionTag: String

    public init(psychologyScore: Double, herdTrapPct: Double, roundNumberStatus: String, sessionTag: String) {
        self.psychologyScore = min(max(psychologyScore, 0), 100)
        self.herdTrapPct = min(max(herdTrapPct, 0), 100)
        self.roundNumberStatus = roundNumberStatus
        self.sessionTag = sessionTag
    }
}

public struct ManualScanDOMSummary: Sendable, Equatable, Codable {
    public let domPrice: Double?
    public let wsPriceDelta: Double?
    public let domPayoutPct: Double?
    public let domTimerSeconds: Int?
    public let sentimentPct: Double?
    public let accountMode: String
    public let selectorHealthPct: Double

    public init(domPrice: Double?, wsPriceDelta: Double?, domPayoutPct: Double?, domTimerSeconds: Int?, sentimentPct: Double?, accountMode: String, selectorHealthPct: Double) {
        self.domPrice = domPrice
        self.wsPriceDelta = wsPriceDelta
        self.domPayoutPct = domPayoutPct
        self.domTimerSeconds = domTimerSeconds
        self.sentimentPct = sentimentPct.map { min(max($0, 0), 100) }
        self.accountMode = accountMode
        self.selectorHealthPct = min(max(selectorHealthPct, 0), 100)
    }
}

public struct DOMTelemetryStatus: Sendable, Equatable, Codable {
    public let isConnected: Bool
    public let selectorHealthPct: Double
    public let activeDomSymbol: String?
    public let domPayoutPct: Double?
    public let accountMode: String
    public let lastUpdated: Date?

    public init(isConnected: Bool = false, selectorHealthPct: Double = 0, activeDomSymbol: String? = nil, domPayoutPct: Double? = nil, accountMode: String = "DEMO", lastUpdated: Date? = nil) {
        self.isConnected = isConnected
        self.selectorHealthPct = min(max(selectorHealthPct, 0), 100)
        self.activeDomSymbol = activeDomSymbol
        self.domPayoutPct = domPayoutPct
        self.accountMode = accountMode
        self.lastUpdated = lastUpdated
    }
}

public struct ManualScanResult: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let timeframe: Timeframe
    public let verdict: ManualScanVerdict
    public let convictionScore: Double
    public let calibratedEV: Double
    public let recommendedExpiry: ExpiryHorizon
    public let isCandleLocked: Bool
    public let secondsToCandleClose: Int
    public let agreeingStrategies: [String]
    public let conflictingStrategies: [String]
    public let mathSummary: ManualScanMathSummary
    public let psychologySummary: ManualScanPsychologySummary
    public let domSummary: ManualScanDOMSummary

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        timeframe: Timeframe,
        verdict: ManualScanVerdict,
        convictionScore: Double,
        calibratedEV: Double,
        recommendedExpiry: ExpiryHorizon,
        isCandleLocked: Bool,
        secondsToCandleClose: Int,
        agreeingStrategies: [String],
        conflictingStrategies: [String],
        mathSummary: ManualScanMathSummary,
        psychologySummary: ManualScanPsychologySummary,
        domSummary: ManualScanDOMSummary
    ) {
        self.id = id
        self.timestamp = timestamp
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.timeframe = timeframe
        self.verdict = verdict
        self.convictionScore = min(max(convictionScore, 0), 100)
        self.calibratedEV = calibratedEV
        self.recommendedExpiry = recommendedExpiry
        self.isCandleLocked = isCandleLocked
        self.secondsToCandleClose = max(0, secondsToCandleClose)
        self.agreeingStrategies = agreeingStrategies
        self.conflictingStrategies = conflictingStrategies
        self.mathSummary = mathSummary
        self.psychologySummary = psychologySummary
        self.domSummary = domSummary
    }
}

public enum ManualScanRunState: Sendable, Equatable {
    case idle
    case scanning(symbol: String)
    case cooldown(remainingSeconds: Int)

    public var isScanning: Bool { if case .scanning = self { return true }; return false }
    public var scanningSymbol: String? { if case .scanning(let symbol) = self { return symbol }; return nil }
    public var cooldownSeconds: Int { if case .cooldown(let sec) = self { return max(0, sec) }; return 0 }
    public var canTriggerScan: Bool { if case .idle = self { return true }; return false }
}
