import Foundation
import GRDB

public enum MarketKind: String, Sendable, Codable, Hashable, CaseIterable {
    case live, otc
}

public enum Timeframe: Int, Sendable, Codable, CaseIterable, Hashable {
    case m1 = 60, m5 = 300, m30 = 1800, h1 = 3600

    public var ewmaLambda: Double {
        switch self {
        case .m1: return 0.88
        case .m5: return 0.90
        case .m30, .h1: return 0.92
        }
    }

    public var shortLabel: String {
        switch self {
        case .m1: return "1m"
        case .m5: return "5m"
        case .m30: return "30m"
        case .h1: return "1h"
        }
    }
}

public enum EntryMode: String, Sendable, Codable, CaseIterable, Hashable {
    case nextCandle, currentCandle

    public func isAllowed(for timeframe: Timeframe) -> Bool {
        if self == .currentCandle && timeframe == .m1 { return false }
        return true
    }

    public var shortBadge: String {
        self == .nextCandle ? "NEXT" : "CUR"
    }
}

public enum ExpiryHorizon: Int, Sendable, Codable, CaseIterable, Hashable {
    case s60 = 60, s120 = 120, s180 = 180, s300 = 300, s600 = 600, s900 = 900, s1800 = 1800, s3600 = 3600

    public var purgeBarsOnM1: Int { rawValue / 60 }
    public var embargoBarsOnM1: Int { max(purgeBarsOnM1, 10) }
    public var usesTurboPayout: Bool { rawValue <= 300 }

    public var shortLabel: String {
        switch self {
        case .s60: return "1m"
        case .s120: return "2m"
        case .s180: return "3m"
        case .s300: return "5m"
        case .s600: return "10m"
        case .s900: return "15m"
        case .s1800: return "30m"
        case .s3600: return "1h"
        }
    }

    public static let baselineVerifiedSlots: Set<ExpiryHorizon> = [.s60, .s300, .s1800, .s3600]

    public func resolved(against verifiedSlots: Set<ExpiryHorizon>) -> ExpiryHorizon {
        let pool = verifiedSlots.isEmpty ? Self.baselineVerifiedSlots : verifiedSlots
        if pool.contains(self) { return self }
        return pool.min { lhs, rhs in
            let dL = abs(lhs.rawValue - rawValue), dR = abs(rhs.rawValue - rawValue)
            if dL == dR { return lhs.rawValue > rhs.rawValue }
            return dL < dR
        } ?? .s300
    }
}

public enum ScanMode: String, Sendable, Codable, Equatable, CaseIterable {
    case focus, watchlist
}

public enum TickSource: String, Sendable, Codable, Equatable {
    case sniffer, derivReference, relay
}

public struct SelectedPairConfig: Sendable, Codable, Equatable, Identifiable {
    public var id: String { symbol }
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public var sortOrder: Int
    public var enabledTimeframes: Set<Timeframe>
    public var entryModeByTimeframe: [Timeframe: EntryMode]

    public init(
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        sortOrder: Int = 0,
        enabledTimeframes: Set<Timeframe> = [.m1, .m5],
        entryModeByTimeframe: [Timeframe: EntryMode] = [:]
    ) {
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.sortOrder = sortOrder
        self.enabledTimeframes = enabledTimeframes
        self.entryModeByTimeframe = entryModeByTimeframe
    }

    public func entryMode(for timeframe: Timeframe, intrabarMasterEnabled: Bool) -> EntryMode {
        guard intrabarMasterEnabled else { return .nextCandle }
        let requested = entryModeByTimeframe[timeframe] ?? .nextCandle
        return requested.isAllowed(for: timeframe) ? requested : .nextCandle
    }
}

public enum PayoutSource: String, Sendable, Codable, Hashable {
    case liveCaptured, syntheticFallback
}

public enum TradeDirection: String, Sendable, Codable, Hashable {
    case call, put
    public var sign: Double { self == .call ? 1.0 : -1.0 }
}

public enum ExpiryMode: String, Sendable, Codable {
    case time, timer
}

public enum StrategyID: String, Sendable, Codable, Hashable, CaseIterable {
    case liveMeanReversion1m5m
    case liveTrendPullback1m5m
    case liveStructural30m1h
    case otcExhaustion1m5m
    case otcDriftContinuation1m5m

    public var displayTitle: String {
        switch self {
        case .liveMeanReversion1m5m: return "Live Mean-Reversion (1m/5m)"
        case .liveTrendPullback1m5m: return "Live Trend-Pullback (1m/5m)"
        case .liveStructural30m1h: return "Live Structural SMC (30m/1h)"
        case .otcExhaustion1m5m: return "OTC Exhaustion Fade (1m/5m)"
        case .otcDriftContinuation1m5m: return "OTC Drift Continuation (1m/5m)"
        }
    }
}

public enum StrategyPromotionStatus: String, Sendable, Codable, Equatable {
    case shadowOnly, demoForwardTesting, realEligible
}

public struct PooledStrategyKey: Sendable, Codable, Hashable {
    public let strategyID: StrategyID
    public let marketKind: MarketKind
    public let expiryHorizon: ExpiryHorizon
    public let entryMode: EntryMode

    public init(
        strategyID: StrategyID,
        marketKind: MarketKind,
        expiryHorizon: ExpiryHorizon,
        entryMode: EntryMode
    ) {
        self.strategyID = strategyID
        self.marketKind = marketKind
        self.expiryHorizon = expiryHorizon
        self.entryMode = entryMode
    }

    public var storageKey: String {
        "\(strategyID.rawValue)|\(marketKind.rawValue)|\(expiryHorizon.rawValue)|\(entryMode.rawValue)"
    }
}

public struct StrategyBucketKey: Sendable, Codable, Hashable {
    public let symbol: String
    public let marketKind: MarketKind
    public let signalTimeframe: Timeframe
    public let expiryHorizon: ExpiryHorizon
    public let strategyID: StrategyID
    public let entryMode: EntryMode

    public init(
        symbol: String,
        marketKind: MarketKind,
        signalTimeframe: Timeframe,
        expiryHorizon: ExpiryHorizon,
        strategyID: StrategyID,
        entryMode: EntryMode
    ) {
        self.symbol = symbol
        self.marketKind = marketKind
        self.signalTimeframe = signalTimeframe
        self.expiryHorizon = expiryHorizon
        self.strategyID = strategyID
        self.entryMode = entryMode
    }

    public var pooledKey: PooledStrategyKey {
        PooledStrategyKey(strategyID: strategyID, marketKind: marketKind, expiryHorizon: expiryHorizon, entryMode: entryMode)
    }

    public var storageKey: String {
        "\(symbol)|\(marketKind.rawValue)|\(signalTimeframe.rawValue)|\(expiryHorizon.rawValue)|\(strategyID.rawValue)|\(entryMode.rawValue)"
    }
}

public struct InstrumentInfo: Sendable, Codable, Equatable, Identifiable {
    public var id: String { symbol }
    public let numericID: Int
    public let symbol: String
    public let displayName: String
    public let marketKind: MarketKind
    public let isOpen: Bool
    public let standardPayoutPct: Double
    public let turboPayoutPct: Double
    public let updatedAt: TimeInterval

    public init(
        numericID: Int,
        symbol: String,
        displayName: String,
        marketKind: MarketKind,
        isOpen: Bool,
        standardPayoutPct: Double,
        turboPayoutPct: Double,
        updatedAt: TimeInterval
    ) {
        self.numericID = numericID
        self.symbol = symbol
        self.displayName = displayName
        self.marketKind = marketKind
        self.isOpen = isOpen
        self.standardPayoutPct = standardPayoutPct
        self.turboPayoutPct = turboPayoutPct
        self.updatedAt = updatedAt
    }

    public func payoutDecimal(for horizon: ExpiryHorizon) -> Double {
        (horizon.usesTurboPayout ? turboPayoutPct : standardPayoutPct) / 100.0
    }
}

public struct TickEvent: Sendable, Equatable {
    public let symbol: String
    public let serverTimestamp: TimeInterval
    public let monotonicArrivalSec: Double
    public let price: Double
    public let source: TickSource

    public init(
        symbol: String,
        serverTimestamp: TimeInterval,
        monotonicArrivalSec: Double,
        price: Double,
        source: TickSource
    ) {
        self.symbol = symbol
        self.serverTimestamp = serverTimestamp
        self.monotonicArrivalSec = monotonicArrivalSec
        self.price = price
        self.source = source
    }
}

public struct ClosedCandle: Sendable, Codable, Equatable {
    public let symbol: String
    public let timeframe: Timeframe
    public let openTime: TimeInterval
    public let open: Double
    public let high: Double
    public let low: Double
    public let close: Double
    public let payoutPct: Double?
    public let payoutSource: PayoutSource
    public let priceAtT0: Double?
    public let priceAtT05: Double?
    public let priceAtT10: Double?
    public let priceAtT20: Double?
    public let second55Price: Double?

    public init(
        symbol: String,
        timeframe: Timeframe,
        openTime: TimeInterval,
        open: Double,
        high: Double,
        low: Double,
        close: Double,
        payoutPct: Double? = nil,
        payoutSource: PayoutSource = .syntheticFallback,
        priceAtT0: Double? = nil,
        priceAtT05: Double? = nil,
        priceAtT10: Double? = nil,
        priceAtT20: Double? = nil,
        second55Price: Double? = nil
    ) {
        self.symbol = symbol
        self.timeframe = timeframe
        self.openTime = openTime
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.payoutPct = payoutPct
        self.payoutSource = payoutSource
        self.priceAtT0 = priceAtT0
        self.priceAtT05 = priceAtT05
        self.priceAtT10 = priceAtT10
        self.priceAtT20 = priceAtT20
        self.second55Price = second55Price
    }

    public var hasIntrabarCheckpoints: Bool {
        priceAtT0 != nil && priceAtT05 != nil && priceAtT10 != nil && priceAtT20 != nil
    }
}

public enum QXPassiveEvent: Sendable {
    case authenticated(ssid: String, isDemo: Bool)
    case authRejected
    case balanceUpdated(liveBalance: Double, demoBalance: Double, isDemoActive: Bool)
    case instrumentsList([InstrumentInfo])
    case activeChartSymbolChanged(symbol: String)
    case depthSentimentUpdated(symbol: String, callRatio: Double)
    case tick(TickEvent)
    case historyChunk(symbol: String, timeframe: Timeframe, index: Int64, bars: [ClosedCandle])
    case uiSettingsApplied(symbol: String, expiryTimestamp: TimeInterval, expiryMode: ExpiryMode, durationSeconds: Int?)
    case orderOpened(orderID: String, symbol: String, direction: TradeDirection, stake: Double, openTime: TimeInterval, expiryTime: TimeInterval, isDemo: Bool)
    case orderClosed(orderID: String, profit: Double, isWin: Bool, isDemo: Bool)
    case engineIOPong(rttSeconds: Double)
    case parseAnomaly(eventName: String, detail: String)
}

public enum TelemetryHealthState: Sendable, Equatable {
    case healthy
    case riskGuardBlind(reason: String)
    case signalsDisabled(reason: String)
}

public protocol TelemetryHealthMonitoring: Actor {
    func currentState() -> TelemetryHealthState
    func recordValidInstrumentsList(at monotonicSec: Double)
    func recordInstrumentsSchemaFailure(_ reason: String)
    func recordOrderTelemetryFailure(_ reason: String, isDemo: Bool)
    func evaluateTimeout(nowMonotonicSec: Double, isAuthenticated: Bool) -> TelemetryHealthState
}

public enum ClockSyncStatus: Sendable, Equatable {
    case unsynced(samplesCollected: Int)
    case synced(offsetSeconds: Double, minRTTSeconds: Double, estimatedErrorMs: Double)
}

public protocol ServerClockSyncing: Actor {
    func ingestTick(serverTimestamp: TimeInterval, monotonicArrivalSec: Double)
    func ingestPingRTT(_ rttSeconds: Double)
    func resetForNetworkChange()
    func currentServerTime() -> TimeInterval?
    func syncStatus() -> ClockSyncStatus
}

public struct ExpiryValidationResult: Sendable, Equatable {
    public let requestedHorizon: ExpiryHorizon
    public let effectiveHorizon: ExpiryHorizon
    public let didFallbackToVerifiedSlot: Bool
    public let targetExpiryEpoch: TimeInterval
    public let isCutoffLocked: Bool
    public let uiDriftSeconds: Double?
    public let isUIAligned: Bool

    public init(
        requestedHorizon: ExpiryHorizon,
        effectiveHorizon: ExpiryHorizon,
        didFallbackToVerifiedSlot: Bool,
        targetExpiryEpoch: TimeInterval,
        isCutoffLocked: Bool,
        uiDriftSeconds: Double?,
        isUIAligned: Bool
    ) {
        self.requestedHorizon = requestedHorizon
        self.effectiveHorizon = effectiveHorizon
        self.didFallbackToVerifiedSlot = didFallbackToVerifiedSlot
        self.targetExpiryEpoch = targetExpiryEpoch
        self.isCutoffLocked = isCutoffLocked
        self.uiDriftSeconds = uiDriftSeconds
        self.isUIAligned = isUIAligned
    }
}

public enum MarketRegime: String, Sendable, Codable {
    case trending, meanReverting, chopOrRandomWalk
}

public enum TradingSession: String, Sendable, Codable {
    case asian, london, londonNYOverlap, lateNY, rolloverBlackout
}

public struct RegimeSnapshot: Sendable, Equatable {
    public let regime: MarketRegime
    public let hurstH2: Double
    public let varianceRatio4: Double
    public let zStar4: Double
    public let chop14: Double
    public let ewmaVolatility: Double
    public let ewmaVolPercentile120: Double
    public let isPinRiskBlocked: Bool
    public let kalmanLevel: Double
    public let kalmanVelocity: Double
    public let kalmanInnovationZ: Double
    public let ouGamma: Double?
    public let ouHalfLifeBars: Double?
    public let session: TradingSession
    public let regimeWeight: Double

    public init(
        regime: MarketRegime,
        hurstH2: Double,
        varianceRatio4: Double,
        zStar4: Double,
        chop14: Double,
        ewmaVolatility: Double,
        ewmaVolPercentile120: Double,
        isPinRiskBlocked: Bool,
        kalmanLevel: Double,
        kalmanVelocity: Double,
        kalmanInnovationZ: Double,
        ouGamma: Double?,
        ouHalfLifeBars: Double?,
        session: TradingSession,
        regimeWeight: Double
    ) {
        self.regime = regime
        self.hurstH2 = hurstH2
        self.varianceRatio4 = varianceRatio4
        self.zStar4 = zStar4
        self.chop14 = chop14
        self.ewmaVolatility = ewmaVolatility
        self.ewmaVolPercentile120 = ewmaVolPercentile120
        self.isPinRiskBlocked = isPinRiskBlocked
        self.kalmanLevel = kalmanLevel
        self.kalmanVelocity = kalmanVelocity
        self.kalmanInnovationZ = kalmanInnovationZ
        self.ouGamma = ouGamma
        self.ouHalfLifeBars = ouHalfLifeBars
        self.session = session
        self.regimeWeight = regimeWeight
    }
}

public enum ToxicBand: String, Sendable, Codable {
    case clean, caution, toxic
}

public struct ToxicRadarReading: Sendable, Equatable {
    public let symbol: String
    public let score: Double
    public let l5rRate: Double
    public let wickBodyRatio: Double
    public let chop14: Double
    public let tickJitterCV: Double
    public let payoutCompressionOverrideActive: Bool

    public init(
        symbol: String,
        score: Double,
        l5rRate: Double,
        wickBodyRatio: Double,
        chop14: Double,
        tickJitterCV: Double,
        payoutCompressionOverrideActive: Bool
    ) {
        self.symbol = symbol
        self.score = score
        self.l5rRate = l5rRate
        self.wickBodyRatio = wickBodyRatio
        self.chop14 = chop14
        self.tickJitterCV = tickJitterCV
        self.payoutCompressionOverrideActive = payoutCompressionOverrideActive
    }

    public var band: ToxicBand { score >= 65 ? .toxic : (score >= 35 ? .caution : .clean) }
}

public struct CrowdTrapReading: Sendable, Equatable {
    public let symbol: String
    public let safeSkewThreshold: Double
    public let crowdCallRatio: Double?
    public let isSentimentVetoedForCall: Bool
    public let isSentimentVetoedForPut: Bool
    public let isRoundNumberPinRisk: Bool

    public init(
        symbol: String,
        safeSkewThreshold: Double,
        crowdCallRatio: Double?,
        isSentimentVetoedForCall: Bool,
        isSentimentVetoedForPut: Bool,
        isRoundNumberPinRisk: Bool
    ) {
        self.symbol = symbol
        self.safeSkewThreshold = safeSkewThreshold
        self.crowdCallRatio = crowdCallRatio
        self.isSentimentVetoedForCall = isSentimentVetoedForCall
        self.isSentimentVetoedForPut = isSentimentVetoedForPut
        self.isRoundNumberPinRisk = isRoundNumberPinRisk
    }

    public func blocks(direction: TradeDirection, hasConfirmedSweepReclaimWick: Bool) -> Bool {
        if direction == .call && isSentimentVetoedForCall { return true }
        if direction == .put && isSentimentVetoedForPut { return true }
        if isRoundNumberPinRisk && !hasConfirmedSweepReclaimWick { return true }
        return false
    }
}

public struct CalibrationInput: Sendable, Equatable {
    public let labOOSWinRate: Double?
    public let labOOSTrades: Int
    public let forwardWins: Int
    public let forwardNonTie: Int
    public let payoutDecimal: Double

    public init(
        labOOSWinRate: Double?,
        labOOSTrades: Int,
        forwardWins: Int,
        forwardNonTie: Int,
        payoutDecimal: Double
    ) {
        self.labOOSWinRate = labOOSWinRate
        self.labOOSTrades = labOOSTrades
        self.forwardWins = forwardWins
        self.forwardNonTie = forwardNonTie
        self.payoutDecimal = payoutDecimal
    }
}

public struct SignalCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let bucket: StrategyBucketKey
    public let displayName: String
    public let tickSource: TickSource
    public let direction: TradeDirection
    public let entryMode: EntryMode
    public let candleOpenTime: TimeInterval
    public let targetExpiryTime: TimeInterval
    public let armReferencePrice: Double?
    public let entryReferencePrice: Double
    public let payoutDecimal: Double
    public let setupQualityScore: Double
    public let calibratedWinProb: Double
    public let expectedValue: Double
    public let toxicScore: Double
    public let ouHalfLifeBars: Double?
    public let rollingBucketWinRate: Double?
    public let rollingBucketSampleCount: Int
    public let regime: RegimeSnapshot
    public let rankScore: Double
    public let promotionStatus: StrategyPromotionStatus
    public let isShadowOnly: Bool

    public init(
        id: UUID = UUID(),
        bucket: StrategyBucketKey,
        displayName: String,
        tickSource: TickSource,
        direction: TradeDirection,
        entryMode: EntryMode,
        candleOpenTime: TimeInterval,
        targetExpiryTime: TimeInterval,
        armReferencePrice: Double?,
        entryReferencePrice: Double,
        payoutDecimal: Double,
        setupQualityScore: Double,
        calibratedWinProb: Double,
        expectedValue: Double,
        toxicScore: Double,
        ouHalfLifeBars: Double?,
        rollingBucketWinRate: Double?,
        rollingBucketSampleCount: Int,
        regime: RegimeSnapshot,
        rankScore: Double,
        promotionStatus: StrategyPromotionStatus,
        isShadowOnly: Bool
    ) {
        self.id = id
        self.bucket = bucket
        self.displayName = displayName
        self.tickSource = tickSource
        self.direction = direction
        self.entryMode = entryMode
        self.candleOpenTime = candleOpenTime
        self.targetExpiryTime = targetExpiryTime
        self.armReferencePrice = armReferencePrice
        self.entryReferencePrice = entryReferencePrice
        self.payoutDecimal = payoutDecimal
        self.setupQualityScore = setupQualityScore
        self.calibratedWinProb = calibratedWinProb
        self.expectedValue = expectedValue
        self.toxicScore = toxicScore
        self.ouHalfLifeBars = ouHalfLifeBars
        self.rollingBucketWinRate = rollingBucketWinRate
        self.rollingBucketSampleCount = rollingBucketSampleCount
        self.regime = regime
        self.rankScore = rankScore
        self.promotionStatus = promotionStatus
        self.isShadowOnly = isShadowOnly
    }

    public var isReferencePriced: Bool { tickSource == .derivReference }
    public var requiresIntrabarWarning: Bool { entryMode == .currentCandle }
}

public enum ArmingState: Sendable, Equatable {
    case scanning
    case disciplineTelemetryOnly(reason: String)
    case arming(candidate: SignalCandidate, secondsToClose: Int)
    case confirmed(signal: SignalCandidate, executionWindowEndsAt: TimeInterval)
    case aborted(symbol: String, reason: String)
}

public protocol ExposureGuarding: Sendable {
    func filterAndSelectWinners(
        candidates: [SignalCandidate],
        scanMode: ScanMode,
        activeOpenTrades: [(symbol: String, direction: TradeDirection)],
        recentLogReturns: [String: ContiguousArray<Double>],
        signalTimeframe: Timeframe,
        minRequiredEV: Double
    ) -> [SignalCandidate]
}

public protocol LedgerMode: Sendable {
    static var isDemoFlag: Int { get }
    static var databaseFilename: String { get }
}

public enum RealMode: LedgerMode {
    public static let isDemoFlag = 0
    public static let databaseFilename = "ledger_real.sqlite"
}

public enum DemoMode: LedgerMode {
    public static let isDemoFlag = 1
    public static let databaseFilename = "ledger_demo.sqlite"
}

public struct PooledCalibrationStats: Sendable, Equatable {
    public let pooledKey: PooledStrategyKey
    public let totalNonTie: Int
    public let wins: Int
    public let trailing20Wins: Int
    public let trailing20Count: Int
    public let consecutiveLosses: Int
    public let isCoolingDownQuarantine: Bool
    public let shadowRecoveryCount: Int
    public let shadowRecoveryWinRate: Double?
    public let wilsonLower95: Double
    public let wilsonUpper95: Double
    public let rawBinomialPValue: Double
    public let holmAdjustedSignificant: Bool
    public let totalBucketsTestedM: Int
    public let repaintRate: Double?
    public let promotionStatus: StrategyPromotionStatus
    public let isAutoMuted: Bool

    public init(
        pooledKey: PooledStrategyKey,
        totalNonTie: Int,
        wins: Int,
        trailing20Wins: Int,
        trailing20Count: Int,
        consecutiveLosses: Int,
        isCoolingDownQuarantine: Bool,
        shadowRecoveryCount: Int,
        shadowRecoveryWinRate: Double?,
        wilsonLower95: Double,
        wilsonUpper95: Double,
        rawBinomialPValue: Double,
        holmAdjustedSignificant: Bool,
        totalBucketsTestedM: Int,
        repaintRate: Double?,
        promotionStatus: StrategyPromotionStatus,
        isAutoMuted: Bool
    ) {
        self.pooledKey = pooledKey
        self.totalNonTie = totalNonTie
        self.wins = wins
        self.trailing20Wins = trailing20Wins
        self.trailing20Count = trailing20Count
        self.consecutiveLosses = consecutiveLosses
        self.isCoolingDownQuarantine = isCoolingDownQuarantine
        self.shadowRecoveryCount = shadowRecoveryCount
        self.shadowRecoveryWinRate = shadowRecoveryWinRate
        self.wilsonLower95 = wilsonLower95
        self.wilsonUpper95 = wilsonUpper95
        self.rawBinomialPValue = rawBinomialPValue
        self.holmAdjustedSignificant = holmAdjustedSignificant
        self.totalBucketsTestedM = totalBucketsTestedM
        self.repaintRate = repaintRate
        self.promotionStatus = promotionStatus
        self.isAutoMuted = isAutoMuted
    }
}

public struct SymbolBreakdownStats: Sendable, Equatable {
    public let bucket: StrategyBucketKey
    public let totalNonTie: Int
    public let wins: Int
    public let trailing20Wins: Int
    public let trailing20Count: Int
    public let repaintRate: Double?
    public let isAutoMuted: Bool

    public init(
        bucket: StrategyBucketKey,
        totalNonTie: Int,
        wins: Int,
        trailing20Wins: Int,
        trailing20Count: Int,
        repaintRate: Double?,
        isAutoMuted: Bool
    ) {
        self.bucket = bucket
        self.totalNonTie = totalNonTie
        self.wins = wins
        self.trailing20Wins = trailing20Wins
        self.trailing20Count = trailing20Count
        self.repaintRate = repaintRate
        self.isAutoMuted = isAutoMuted
    }
}

public protocol ShadowSignalStoring: Actor {
    func recordSignal(_ signal: SignalCandidate) throws
    func updateLag1sPrice(signalID: UUID, priceLag1s: Double) throws
    func recordIntrabarCloseCheck(signalID: UUID, stillHeldAtCandleClose: Bool) throws
    func gradeExpiredSignals(symbol: String, expiryTime: TimeInterval, closePrice: Double) throws
    func pooledCalibrationStats(for key: PooledStrategyKey) throws -> PooledCalibrationStats
    func symbolBreakdownStats(for bucket: StrategyBucketKey) throws -> SymbolBreakdownStats
    func recomputePooledHolmBonferroniAndPromotions() throws
}

public protocol LedgerStoring<Mode>: Actor {
    associatedtype Mode: LedgerMode
    func recordPassiveFill(orderID: String, symbol: String, direction: TradeDirection, stake: Double, openTime: TimeInterval, expiryTime: TimeInterval) throws
    func settlePassiveFill(orderID: String, profit: Double, isWin: Bool) throws
    func loadDailyEquitySummary(for utcDay: String) throws -> (startingEquity: Double, currentEquity: Double, peakEquity: Double, tradesToday: Int, consecutiveLosses: Int, lastLossStake: Double?)
    func saveLockoutAnchor(_ anchor: LockoutAnchor?) throws
    func loadLockoutAnchor() throws -> LockoutAnchor?
}

public enum RiskLockReason: String, Sendable, Codable {
    case consecutiveLosses, antiMartingaleTiltBreaker, dailyStopLoss, dailyMaxTrades, dailyProfitTarget, profitGivebackGuard
}

public struct LockoutAnchor: Sendable, Codable, Equatable {
    public let unlockServerEpoch: TimeInterval
    public let bootTimeSec: Int64
    public let startMonotonicSec: Double
    public let durationSec: Double
    public let reason: RiskLockReason

    public init(
        unlockServerEpoch: TimeInterval,
        bootTimeSec: Int64,
        startMonotonicSec: Double,
        durationSec: Double,
        reason: RiskLockReason
    ) {
        self.unlockServerEpoch = unlockServerEpoch
        self.bootTimeSec = bootTimeSec
        self.startMonotonicSec = startMonotonicSec
        self.durationSec = durationSec
        self.reason = reason
    }
}

public enum SessionRiskState: Sendable, Equatable {
    case active(recommendedStakeFraction: Double)
    case cautionHalfSize(recommendedStakeFraction: Double, minEVRequired: Double)
    case cooldownLocked(anchor: LockoutAnchor)
    case dailyStopLocked(anchor: LockoutAnchor)
    case dailyProfitLocked(anchor: LockoutAnchor)
}

public protocol SessionRiskGuarding: Actor {
    func currentState(nowServerEpoch: TimeInterval?, healthState: TelemetryHealthState) -> SessionRiskState
    func evaluateStakeGuidance(winProb: Double, payoutDecimal: Double, nowServerEpoch: TimeInterval?, healthState: TelemetryHealthState) -> SessionRiskState
    func onPassiveOrderOpened(stake: Double, equity: Double, nowServerEpoch: TimeInterval?) throws -> SessionRiskState
    func onPassiveOrderClosed(profit: Double, isWin: Bool, equity: Double, nowServerEpoch: TimeInterval?) throws -> SessionRiskState
}

public struct WalkForwardConfig: Sendable {
    public let pooledKey: PooledStrategyKey
    public let symbols: [String]
    public let signalTimeframe: Timeframe
    public let folds: Int
    public let tapLagSeconds: [Double]
    public let payoutTiers: [Double]
    public let bootstrapPaths: Int
    public let meanBlockLength: Double

    public init(
        pooledKey: PooledStrategyKey,
        symbols: [String],
        signalTimeframe: Timeframe,
        folds: Int = 5,
        tapLagSeconds: [Double] = [0.0, 0.5, 1.0, 2.0],
        payoutTiers: [Double] = [0.75, 0.80, 0.82, 0.85, 0.90],
        bootstrapPaths: Int = 10_000,
        meanBlockLength: Double = 8.0
    ) {
        self.pooledKey = pooledKey
        self.symbols = symbols
        self.signalTimeframe = signalTimeframe
        self.folds = folds
        self.tapLagSeconds = tapLagSeconds
        self.payoutTiers = payoutTiers
        self.bootstrapPaths = bootstrapPaths
        self.meanBlockLength = meanBlockLength
    }
}

public enum WalkForwardOutcome: Sendable, Equatable {
    case insufficientData(reason: String, oosTradeCount: Int)
    case completed(WalkForwardReport)
}

public struct WalkForwardReport: Sendable, Equatable {
    public let pooledKey: PooledStrategyKey
    public let effectiveExpiryHorizon: ExpiryHorizon
    public let oosTradeCount: Int
    public let oosWinRate: Double
    public let wilsonLower95: Double
    public let usedSyntheticPayouts: Bool
    public let skippedGatesNotice: [String]
    public let evByTapLag: [Double: Double]
    public let evByPayoutTier: [Double: Double]
    public let positiveFoldRatio: Double
    public let bootstrapP50MDD: Double
    public let bootstrapP95MDD: Double
    public let bootstrapP99MDD: Double
    public let bootstrapP99LossStreak: Int
    public let probabilityDD20Pct: Double
    public let passesDemoPromotionGate: Bool

    public init(
        pooledKey: PooledStrategyKey,
        effectiveExpiryHorizon: ExpiryHorizon,
        oosTradeCount: Int,
        oosWinRate: Double,
        wilsonLower95: Double,
        usedSyntheticPayouts: Bool,
        skippedGatesNotice: [String],
        evByTapLag: [Double: Double],
        evByPayoutTier: [Double: Double],
        positiveFoldRatio: Double,
        bootstrapP50MDD: Double,
        bootstrapP95MDD: Double,
        bootstrapP99MDD: Double,
        bootstrapP99LossStreak: Int,
        probabilityDD20Pct: Double,
        passesDemoPromotionGate: Bool
    ) {
        self.pooledKey = pooledKey
        self.effectiveExpiryHorizon = effectiveExpiryHorizon
        self.oosTradeCount = oosTradeCount
        self.oosWinRate = oosWinRate
        self.wilsonLower95 = wilsonLower95
        self.usedSyntheticPayouts = usedSyntheticPayouts
        self.skippedGatesNotice = skippedGatesNotice
        self.evByTapLag = evByTapLag
        self.evByPayoutTier = evByPayoutTier
        self.positiveFoldRatio = positiveFoldRatio
        self.bootstrapP50MDD = bootstrapP50MDD
        self.bootstrapP95MDD = bootstrapP95MDD
        self.bootstrapP99MDD = bootstrapP99MDD
        self.bootstrapP99LossStreak = bootstrapP99LossStreak
        self.probabilityDD20Pct = probabilityDD20Pct
        self.passesDemoPromotionGate = passesDemoPromotionGate
    }
}

public struct HUDRenderModel: Sendable, Equatable {
    public let accountIsDemo: Bool
    public let connectionIsLive: Bool
    public let healthState: TelemetryHealthState
    public let scanMode: ScanMode
    public let scanningSummaryLabel: String
    public let activeSymbol: String
    public let activeTickSource: TickSource
    public let armingState: ArmingState
    public let riskState: SessionRiskState
    public let countdownSeconds: Int?
    public let expiryMismatchWarning: Bool
    public let reflexDriftAdvisory: String?

    public init(
        accountIsDemo: Bool,
        connectionIsLive: Bool,
        healthState: TelemetryHealthState,
        scanMode: ScanMode,
        scanningSummaryLabel: String,
        activeSymbol: String,
        activeTickSource: TickSource,
        armingState: ArmingState,
        riskState: SessionRiskState,
        countdownSeconds: Int?,
        expiryMismatchWarning: Bool,
        reflexDriftAdvisory: String? = nil
    ) {
        self.accountIsDemo = accountIsDemo
        self.connectionIsLive = connectionIsLive
        self.healthState = healthState
        self.scanMode = scanMode
        self.scanningSummaryLabel = scanningSummaryLabel
        self.activeSymbol = activeSymbol
        self.activeTickSource = activeTickSource
        self.armingState = armingState
        self.riskState = riskState
        self.countdownSeconds = countdownSeconds
        self.expiryMismatchWarning = expiryMismatchWarning
        self.reflexDriftAdvisory = reflexDriftAdvisory
    }
}

@MainActor
public protocol PiPHUDCoordinating: AnyObject {
    func startPiPIfReady()
    func stopPiPWithoutDestroyingLayer()
    func updateModel(_ model: HUDRenderModel)
    func applyThermalTier(_ state: ProcessInfo.ThermalState)
}

public struct ProtocolConfig: Sendable, Codable, Equatable {
    public var mirrorHosts: [String]
    public var activeMirrorIndex: Int
    public var colSymbol: Int
    public var colDisplayName: Int
    public var colStandardPayout: Int
    public var colIsOpen: Int
    public var colTurboPayout: Int
    public var assetAddButtonSelector: String
    public var assetSearchInputSelector: String
    public var verifiedExpirySlots: Set<ExpiryHorizon>
    public var enableExperimentalMarketDataSubscriptions: Bool
    public var enableExperimentalBackgroundRelay: Bool
    public var enableExperimentalCurrentCandle: Bool

    public init(
        mirrorHosts: [String] = ["qxbroker.com", "market-qx.pro"],
        activeMirrorIndex: Int = 0,
        colSymbol: Int = 1,
        colDisplayName: Int = 2,
        colStandardPayout: Int = 5,
        colIsOpen: Int = 14,
        colTurboPayout: Int = 18,
        assetAddButtonSelector: String = "button.asset-select__button, .tab__add-button",
        assetSearchInputSelector: String = "input.asset-select__search-input, input[placeholder*='Search']",
        verifiedExpirySlots: Set<ExpiryHorizon> = ExpiryHorizon.baselineVerifiedSlots,
        enableExperimentalMarketDataSubscriptions: Bool = false,
        enableExperimentalBackgroundRelay: Bool = false,
        enableExperimentalCurrentCandle: Bool = false
    ) {
        self.mirrorHosts = mirrorHosts
        self.activeMirrorIndex = activeMirrorIndex
        self.colSymbol = colSymbol
        self.colDisplayName = colDisplayName
        self.colStandardPayout = colStandardPayout
        self.colIsOpen = colIsOpen
        self.colTurboPayout = colTurboPayout
        self.assetAddButtonSelector = assetAddButtonSelector
        self.assetSearchInputSelector = assetSearchInputSelector
        self.verifiedExpirySlots = verifiedExpirySlots
        self.enableExperimentalMarketDataSubscriptions = enableExperimentalMarketDataSubscriptions
        self.enableExperimentalBackgroundRelay = enableExperimentalBackgroundRelay
        self.enableExperimentalCurrentCandle = enableExperimentalCurrentCandle
    }

    public var activeMirrorHost: String {
        guard !mirrorHosts.isEmpty else { return "qxbroker.com" }
        let idx = min(max(activeMirrorIndex, 0), mirrorHosts.count - 1)
        return mirrorHosts[idx]
    }
}
