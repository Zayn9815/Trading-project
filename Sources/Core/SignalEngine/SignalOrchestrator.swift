import Foundation

/// Central Quantitative Signal Orchestrator enforcing Selection, Thermal Cap, Pin-Risk,
/// Regime, OU Half-Life, Crowd-Trap, Health Kill-Switch, Calibration, Promotion, and Exposure Guard.
public actor SignalOrchestrator {
    private var scanMode: ScanMode = .focus
    private var selectedPairs: [SelectedPairConfig] = []
    private var thermalPairCap: Int = 5
    private var aggregators: [String: CandleAggregator] = [:]
    private var instrumentsBySymbol: [String: InstrumentInfo] = [:]
    private var sentimentBySymbol: [String: Double] = [:]
    private var activeOpenTrades: [(orderID: String, symbol: String, direction: TradeDirection)] = []
    private var isDemoMode: Bool = true
    private var intrabarMasterEnabled: Bool = false
    private var verifiedExpirySlots: Set<ExpiryHorizon> = ExpiryHorizon.baselineVerifiedSlots

    public let toxicRadar: OTCToxicPairRadar
    public let intrabarEvaluator: IntrabarEvaluator
    public let armingFSM: ArmingStateMachine
    private let exposureGuard: ExposureCorrelationGuard
    private let healthMonitor: TelemetryHealthMonitor
    private let externalFeeds: ExternalFeedsClient

    public init(
        toxicRadar: OTCToxicPairRadar = OTCToxicPairRadar(),
        intrabarEvaluator: IntrabarEvaluator = IntrabarEvaluator(),
        armingFSM: ArmingStateMachine = ArmingStateMachine(),
        exposureGuard: ExposureCorrelationGuard = ExposureCorrelationGuard(),
        healthMonitor: TelemetryHealthMonitor,
        externalFeeds: ExternalFeedsClient
    ) {
        self.toxicRadar = toxicRadar
        self.intrabarEvaluator = intrabarEvaluator
        self.armingFSM = armingFSM
        self.exposureGuard = exposureGuard
        self.healthMonitor = healthMonitor
        self.externalFeeds = externalFeeds
    }

    public func effectiveActivePairs() -> [SelectedPairConfig] {
        let modeCap = (scanMode == .focus) ? 1 : 5
        let effectiveCap = min(selectedPairs.count, min(modeCap, thermalPairCap))
        return Array(selectedPairs.sorted { $0.sortOrder < $1.sortOrder }.prefix(effectiveCap))
    }

    public func updateThermalPairCap(_ cap: Int) async {
        thermalPairCap = max(1, cap)
        await reconcileAggregators()
    }

    public func updateScanConfiguration(
        scanMode: ScanMode,
        selectedPairs: [SelectedPairConfig],
        intrabarMasterEnabled: Bool,
        verifiedExpirySlots: Set<ExpiryHorizon>
    ) async {
        let oldSymbols = Set(effectiveActivePairs().map(\.symbol))
        self.scanMode = scanMode
        self.selectedPairs = selectedPairs
        self.intrabarMasterEnabled = intrabarMasterEnabled
        self.verifiedExpirySlots = verifiedExpirySlots.isEmpty ? ExpiryHorizon.baselineVerifiedSlots : verifiedExpirySlots

        let newSymbols = Set(effectiveActivePairs().map(\.symbol))
        if oldSymbols != newSymbols {
            _ = await armingFSM.handleSettingsChanged()
        }
        await reconcileAggregators()
    }

    public func removeSelectedPair(symbol: String) async {
        selectedPairs.removeAll { $0.symbol == symbol }
        if let agg = aggregators.removeValue(forKey: symbol) {
            await agg.stopAndClear()
        }
        await intrabarEvaluator.reset(symbol: symbol)
        _ = await armingFSM.handlePairChanged(newActiveSymbol: effectiveActivePairs().first?.symbol ?? "")
    }

    public func activeAggregatorSymbols() -> Set<String> {
        Set(aggregators.keys)
    }

    public func updateInstruments(_ list: [InstrumentInfo]) {
        for info in list {
            instrumentsBySymbol[info.symbol] = info
        }
    }

    public func updateSentiment(symbol: String, callRatio: Double) {
        sentimentBySymbol[symbol] = callRatio
    }

    public func setAccountMode(isDemo: Bool) {
        isDemoMode = isDemo
    }

    public func noteOrderOpened(orderID: String, symbol: String, direction: TradeDirection) {
        activeOpenTrades.append((orderID, symbol, direction))
    }

    public func noteOrderClosed(orderID: String) {
        activeOpenTrades.removeAll { $0.orderID == orderID }
    }

    public func hasActiveOrder(for symbol: String) -> Bool {
        activeOpenTrades.contains { $0.symbol == symbol }
    }

    private func reconcileAggregators() async {
        let active = effectiveActivePairs()
        let activeSet = Set(active.map(\.symbol))

        for (sym, agg) in aggregators where !activeSet.contains(sym) {
            await agg.stopAndClear()
            aggregators.removeValue(forKey: sym)
            await intrabarEvaluator.reset(symbol: sym)
        }

        for cfg in active {
            if let agg = aggregators[cfg.symbol] {
                await agg.updateEnabledTimeframes(cfg.enabledTimeframes)
            } else {
                aggregators[cfg.symbol] = CandleAggregator(symbol: cfg.symbol, enabledTimeframes: cfg.enabledTimeframes)
            }
        }
    }

    /// Evaluates a closed candle for a selected pair through all 5 quantitative layers.
    /// Returns a `SignalCandidate` (which may be `isShadowOnly = true` when collecting forward `N`).
    public func evaluateClosedCandle(
        _ candle: ClosedCandle,
        pairConfig: SelectedPairConfig,
        tickSource: TickSource,
        calibrationStats: PooledCalibrationStats?,
        labOOSWinRate: Double?,
        labOOSTrades: Int,
        minRequiredEV: Double
    ) async -> SignalCandidate? {
        guard pairConfig.enabledTimeframes.contains(candle.timeframe) else { return nil }
        let health = await healthMonitor.currentState()
        guard health == .healthy else { return nil }

        guard let agg = aggregators[candle.symbol] else { return nil }
        let bars = await agg.closedBars(for: candle.timeframe)
        guard bars.count >= 200 else { return nil }

        let regime = RegimeClassifier.evaluate(candles: bars, timeframe: candle.timeframe, marketKind: pairConfig.marketKind)
        guard !regime.isPinRiskBlocked, regime.regime != .chopOrRandomWalk else { return nil }

        let info = instrumentsBySymbol[candle.symbol]
        let defaultPayoutPct = pairConfig.marketKind == .otc ? 85.0 : 82.0
        let jitterCV = await agg.tickJitterCV()
        let atrSeries = VectorIndicators.atrSeries(candles: bars, period: 14)
        let currATR = atrSeries.last ?? 1e-5

        let rawSetup: RawStrategySetup?
        var toxicScore = 0.0

        if pairConfig.marketKind == .live {
            // Live pre-gates: news blackout + external reference price anomaly guard
            let inNews = await externalFeeds.isInHighImpactNewsBlackout(
                symbol: candle.symbol,
                marketKind: .live,
                serverEpoch: candle.openTime + Double(candle.timeframe.rawValue)
            )
            guard !inNews else { return nil }

            let refOK = await externalFeeds.isLivePriceWithinReferenceGuard(
                symbol: candle.symbol,
                quotexPrice: candle.close,
                atr1m: currATR
            )
            guard refOK else { return nil }

            let htfBars = (candle.timeframe == .m1 || candle.timeframe == .m5) ? await agg.closedBars(for: .m30) : nil
            rawSetup = LiveStrategyEngine.evaluate(
                candles: bars,
                higherTFCandles: htfBars,
                timeframe: candle.timeframe,
                regime: regime,
                verifiedExpirySlots: verifiedExpirySlots
            )
        } else {
            let turboPayout = info?.turboPayoutPct ?? defaultPayoutPct
            let toxic = await toxicRadar.evaluate(
                symbol: candle.symbol,
                recentCandles: bars,
                chop14: regime.chop14,
                tickJitterCV: jitterCV,
                currentTurboPayoutPct: turboPayout,
                nowTimestamp: candle.openTime + Double(candle.timeframe.rawValue)
            )
            toxicScore = toxic.score
            await toxicRadar.recordClosedOTCCandleL5R(
                symbol: candle.symbol,
                candle: candle,
                hadActiveOrder: hasActiveOrder(for: candle.symbol)
            )

            let crowd = OTCCrowdTrapShield.evaluate(
                symbol: candle.symbol,
                payoutDecimal: turboPayout / 100.0,
                crowdCallRatio: sentimentBySymbol[candle.symbol],
                currentPrice: candle.close,
                atr14: currATR,
                l5rRate: toxic.l5rRate
            )

            let htfBars = (candle.timeframe == .m5) ? await agg.closedBars(for: .m30) : nil
            rawSetup = OTCStrategyEngine.evaluate(
                candles: bars,
                higherTFCandles: htfBars,
                timeframe: candle.timeframe,
                regime: regime,
                toxicReading: toxic,
                crowdTrap: crowd,
                verifiedExpirySlots: verifiedExpirySlots
            )
        }

        guard let setup = rawSetup else { return nil }

        let effectiveHorizon = setup.requestedExpiry.resolved(against: verifiedExpirySlots)
        let entryEpoch = candle.openTime + Double(candle.timeframe.rawValue)
        let expiryEpoch = entryEpoch + Double(effectiveHorizon.rawValue)

        // Suppress Live FX 1h signals crossing daily rollover (21:55–22:10 GMT)
        if BinaryExpiryCalculator.crossesLiveFXRolloverBlackout(
            entryServerEpoch: entryEpoch,
            expiryServerEpoch: expiryEpoch,
            marketKind: pairConfig.marketKind,
            horizon: effectiveHorizon
        ) {
            return nil
        }

        let payoutDec = info?.payoutDecimal(for: effectiveHorizon) ?? (defaultPayoutPct / 100.0)
        let payoutFloor = pairConfig.marketKind == .otc ? 0.82 : 0.80
        guard payoutDec >= payoutFloor else { return nil }

        let cal = StatisticalCalibration.calibrate(CalibrationInput(
            labOOSWinRate: labOOSWinRate,
            labOOSTrades: labOOSTrades,
            forwardWins: calibrationStats?.wins ?? 0,
            forwardNonTie: calibrationStats?.totalNonTie ?? 0,
            payoutDecimal: payoutDec
        ))

        let promotion = calibrationStats?.promotionStatus ?? .shadowOnly
        let isQuarantined = (calibrationStats?.isCoolingDownQuarantine ?? false) || (calibrationStats?.isAutoMuted ?? false)

        let allowedForAccount: Bool
        if isDemoMode {
            allowedForAccount = (promotion == .demoForwardTesting || promotion == .realEligible) && !isQuarantined
        } else {
            allowedForAccount = (promotion == .realEligible) && !isQuarantined
        }

        let isShadowOnly = !allowedForAccount || (cal.expectedValue < minRequiredEV)
        let rankScore = cal.expectedValue * (1.0 - 0.50 * (toxicScore / 100.0)) * regime.regimeWeight

        let bucket = StrategyBucketKey(
            symbol: candle.symbol,
            marketKind: pairConfig.marketKind,
            signalTimeframe: candle.timeframe,
            expiryHorizon: effectiveHorizon,
            strategyID: setup.strategyID,
            entryMode: .nextCandle
        )

        let rollingWR: Double? = {
            guard let st = calibrationStats, st.trailing20Count > 0 else { return nil }
            return Double(st.trailing20Wins) / Double(st.trailing20Count)
        }()

        return SignalCandidate(
            bucket: bucket,
            displayName: pairConfig.displayName,
            tickSource: tickSource,
            direction: setup.direction,
            entryMode: .nextCandle,
            candleOpenTime: candle.openTime,
            targetExpiryTime: expiryEpoch,
            armReferencePrice: candle.close,
            entryReferencePrice: candle.close,
            payoutDecimal: payoutDec,
            setupQualityScore: setup.setupQualityScore,
            calibratedWinProb: cal.calibratedWinProb,
            expectedValue: cal.expectedValue,
            toxicScore: toxicScore,
            ouHalfLifeBars: regime.ouHalfLifeBars,
            rollingBucketWinRate: rollingWR,
            rollingBucketSampleCount: calibrationStats?.totalNonTie ?? 0,
            regime: regime,
            rankScore: rankScore,
            promotionStatus: promotion,
            isShadowOnly: isShadowOnly
        )
    }
}
