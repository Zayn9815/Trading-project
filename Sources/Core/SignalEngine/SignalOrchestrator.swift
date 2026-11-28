import Foundation

public struct TickEvaluationResult: Sendable {
    public let newlyClosedCandles: [ClosedCandle]
    public let emittedCandidates: [SignalCandidate]
    public let confirmedSignal: SignalCandidate?
    public let armingState: ArmingState
    public let secondsToClose: Int?
}

public actor SignalOrchestrator {
    private var scanMode: ScanMode = .focus
    private var selectedPairs: [SelectedPairConfig] = []
    private var thermalPairCap: Int = 5
    private var aggregators: [String: CandleAggregator] = [:]
    private var instrumentsBySymbol: [String: InstrumentInfo] = [:]
    private var sentimentBySymbol: [String: Double] = [:]
    private var latestTickBySymbol: [String: TickEvent] = [:]
    private var latestDOMSnapshot: DOMMarketSnapshot?
    private var activeOpenTrades: [(orderID: String, symbol: String, direction: TradeDirection)] = []
    private var isDemoMode: Bool = true
    private var intrabarMasterEnabled: Bool = false
    private var verifiedExpirySlots: Set<ExpiryHorizon> = ExpiryHorizon.baselineVerifiedSlots
    private var consecutiveLosses: Int = 0
    private var recentReflexLagMs: Double?

    public let toxicRadar: OTCToxicPairRadar
    public let intrabarEvaluator: IntrabarEvaluator
    public let armingFSM: ArmingStateMachine
    public let stabilityGuard: SignalStabilityGuard
    private let exposureGuard: ExposureCorrelationGuard
    private let healthMonitor: TelemetryHealthMonitor
    private let externalFeeds: ExternalFeedsClient
    private let domValidator: DOMCrossValidator

    public init(
        toxicRadar: OTCToxicPairRadar = OTCToxicPairRadar(),
        intrabarEvaluator: IntrabarEvaluator = IntrabarEvaluator(),
        armingFSM: ArmingStateMachine = ArmingStateMachine(),
        stabilityGuard: SignalStabilityGuard = SignalStabilityGuard(),
        exposureGuard: ExposureCorrelationGuard = ExposureCorrelationGuard(),
        healthMonitor: TelemetryHealthMonitor,
        externalFeeds: ExternalFeedsClient,
        domValidator: DOMCrossValidator = DOMCrossValidator()
    ) {
        self.toxicRadar = toxicRadar
        self.intrabarEvaluator = intrabarEvaluator
        self.armingFSM = armingFSM
        self.stabilityGuard = stabilityGuard
        self.exposureGuard = exposureGuard
        self.healthMonitor = healthMonitor
        self.externalFeeds = externalFeeds
        self.domValidator = domValidator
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
        let norm = QuotexFrameParser.normalizeSymbol(symbol)
        selectedPairs.removeAll { QuotexFrameParser.normalizeSymbol($0.symbol) == norm || $0.symbol == symbol }
        if let agg = aggregators.removeValue(forKey: symbol) {
            await agg.stopAndClear()
        }
        await intrabarEvaluator.reset(symbol: symbol)
        await stabilityGuard.reset(symbol: symbol)
        _ = await armingFSM.handlePairChanged(newActiveSymbol: effectiveActivePairs().first?.symbol ?? "")
    }

    public func activeAggregatorSymbols() -> Set<String> { Set(aggregators.keys) }

    public func updateInstruments(_ list: [InstrumentInfo]) {
        for info in list {
            instrumentsBySymbol[info.symbol] = info
            let norm = QuotexFrameParser.normalizeSymbol(info.symbol)
            if !norm.isEmpty { instrumentsBySymbol[norm] = info }
        }
    }

    public func updateSentiment(symbol: String, callRatio: Double) {
        let clamped = min(max(callRatio, 0.0), 1.0)
        sentimentBySymbol[symbol] = clamped
        let norm = QuotexFrameParser.normalizeSymbol(symbol)
        if !norm.isEmpty { sentimentBySymbol[norm] = clamped }
    }

    public func updateDOMSnapshot(_ snapshot: DOMMarketSnapshot) {
        latestDOMSnapshot = snapshot
        if let ratio = snapshot.sentimentCallRatio,
           let sym = snapshot.normalizedSymbol ?? snapshot.activeAssetName,
           !sym.isEmpty {
            updateSentiment(symbol: sym, callRatio: ratio)
        }
    }

    public func updateBehavioralContext(consecutiveLosses: Int, reflexLagMs: Double?) {
        self.consecutiveLosses = max(0, consecutiveLosses)
        self.recentReflexLagMs = reflexLagMs
    }

    public func setAccountMode(isDemo: Bool) { isDemoMode = isDemo }
    public func noteOrderOpened(orderID: String, symbol: String, direction: TradeDirection) { activeOpenTrades.append((orderID, symbol, direction)) }
    public func noteOrderClosed(orderID: String) { activeOpenTrades.removeAll { $0.orderID == orderID } }
    public func hasActiveOrder(for symbol: String) -> Bool { activeOpenTrades.contains { $0.symbol == symbol } }

    public func seedHistory(symbol: String, timeframe: Timeframe, bars: [ClosedCandle]) async {
        guard !bars.isEmpty else { return }
        if let agg = aggregators[symbol] {
            await agg.seedHistoricalBars(bars, for: timeframe)
            return
        }
        let norm = QuotexFrameParser.normalizeSymbol(symbol)
        if let agg = aggregators[norm] {
            await agg.seedHistoricalBars(bars, for: timeframe)
        }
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

    public func ingestTickAndEvaluate(
        _ tick: TickEvent,
        nowServerEpoch: TimeInterval,
        minRequiredEV: Double,
        calibrationLookup: (@Sendable (PooledStrategyKey) async -> PooledCalibrationStats?)? = nil
    ) async -> TickEvaluationResult {
        let normSym = QuotexFrameParser.normalizeSymbol(tick.symbol)
        latestTickBySymbol[tick.symbol] = tick
        if !normSym.isEmpty { latestTickBySymbol[normSym] = tick }

        guard let pairConfig = effectiveActivePairs().first(where: {
            $0.symbol == tick.symbol || QuotexFrameParser.normalizeSymbol($0.symbol) == normSym
        }), let agg = aggregators[pairConfig.symbol] else {
            let st = await armingFSM.expireWindowIfNeeded(nowServerEpoch: nowServerEpoch)
            return TickEvaluationResult(newlyClosedCandles: [], emittedCandidates: [], confirmedSignal: nil, armingState: st, secondsToClose: nil)
        }

        let info = instrumentsBySymbol[pairConfig.symbol] ?? instrumentsBySymbol[normSym]
        let aggResult = await agg.ingestTick(
            tick,
            livePayoutPct: info?.turboPayoutPct,
            payoutSource: info != nil ? .liveCaptured : .syntheticFallback
        )

        _ = await armingFSM.expireWindowIfNeeded(nowServerEpoch: nowServerEpoch)

        var emitted: [SignalCandidate] = []
        var confirmed: SignalCandidate?

        for closed in aggResult.closedCandles {
            if let candidate = await evaluateClosedCandle(
                closed,
                pairConfig: pairConfig,
                tickSource: tick.source,
                calibrationStats: nil,
                labOOSWinRate: nil,
                labOOSTrades: 0,
                minRequiredEV: minRequiredEV,
                calibrationLookup: calibrationLookup
            ) {
                let stability = await stabilityGuard.evaluateAndLock(
                    symbol: closed.symbol,
                    timeframe: closed.timeframe,
                    candleOpenTime: closed.openTime,
                    direction: candidate.direction,
                    phase: .closedCandle,
                    qualityScore: candidate.convictionScore ?? candidate.setupQualityScore,
                    nowServerEpoch: nowServerEpoch,
                    commitAsEmitted: true
                )
                if stability.isApproved {
                    emitted.append(candidate)
                    let fsmState = await armingFSM.confirmNextCandle(
                        candidate: candidate,
                        currentPrice: tick.price,
                        nowServerEpoch: nowServerEpoch
                    )
                    if case .confirmed(let sig, _) = fsmState {
                        confirmed = sig
                    }
                }
            }
        }

        let primaryTF: Timeframe = pairConfig.enabledTimeframes.contains(.m1)
            ? .m1
            : (pairConfig.enabledTimeframes.sorted { $0.rawValue < $1.rawValue }.first ?? .m1)
        let secToClose: Int? = aggResult.formingByTimeframe[primaryTF].map { forming in
            max(0, Int(ceil((forming.openTime + Double(primaryTF.rawValue)) - nowServerEpoch)))
        }

        let finalState = await armingFSM.currentState()
        return TickEvaluationResult(
            newlyClosedCandles: aggResult.closedCandles,
            emittedCandidates: emitted,
            confirmedSignal: confirmed,
            armingState: finalState,
            secondsToClose: secToClose
        )
    }

    public func evaluateClosedCandle(
        _ candle: ClosedCandle,
        pairConfig: SelectedPairConfig,
        tickSource: TickSource,
        calibrationStats: PooledCalibrationStats?,
        labOOSWinRate: Double?,
        labOOSTrades: Int,
        minRequiredEV: Double,
        calibrationLookup: (@Sendable (PooledStrategyKey) async -> PooledCalibrationStats?)? = nil
    ) async -> SignalCandidate? {
        guard pairConfig.enabledTimeframes.contains(candle.timeframe) else { return nil }
        let health = await healthMonitor.currentState()
        guard health == .healthy else { return nil }

        guard let agg = aggregators[candle.symbol] else { return nil }
        let bars = await agg.closedBars(for: candle.timeframe)
        guard bars.count >= 200 else { return nil }

        let regime = RegimeClassifier.evaluate(candles: bars, timeframe: candle.timeframe, marketKind: pairConfig.marketKind)
        guard !regime.isPinRiskBlocked, regime.regime != .chopOrRandomWalk else { return nil }

        let mathSnap = AdvancedQuantMath.evaluateSnapshot(candles: bars, timeframe: candle.timeframe)
        guard !mathSnap.entropy.isChaosBlocked else { return nil }

        let normSym = QuotexFrameParser.normalizeSymbol(candle.symbol)
        let info = instrumentsBySymbol[candle.symbol] ?? instrumentsBySymbol[normSym]
        let defaultPayoutPct = pairConfig.marketKind == .otc ? 85.0 : 82.0
        let jitterCV = await agg.tickJitterCV()
        let atrSeries = VectorIndicators.atrSeries(candles: bars, period: 14)
        let currATR = atrSeries.last ?? 1e-5
        let crowdRatio = sentimentBySymbol[candle.symbol] ?? sentimentBySymbol[normSym] ?? latestDOMSnapshot?.sentimentCallRatio

        let psychology = MarketPsychologyEngine.evaluate(
            candles: bars,
            regime: regime,
            marketKind: pairConfig.marketKind,
            crowdCallRatio: crowdRatio,
            atr14: currATR,
            consecutiveLosses: consecutiveLosses,
            reflexLagMs: recentReflexLagMs
        )

        var setups: [RawStrategySetup] = []
        var toxicScore = 0.0
        var crowdTrapReading: CrowdTrapReading?
        var isCautionMode = false

        if pairConfig.marketKind == .live {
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
            setups = LiveStrategyEngine.evaluateAll(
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
            isCautionMode = (toxic.band == .caution)
            await toxicRadar.recordClosedOTCCandleL5R(
                symbol: candle.symbol,
                candle: candle,
                hadActiveOrder: hasActiveOrder(for: candle.symbol)
            )

            let crowd = OTCCrowdTrapShield.evaluate(
                symbol: candle.symbol,
                payoutDecimal: turboPayout / 100.0,
                crowdCallRatio: crowdRatio,
                currentPrice: candle.close,
                atr14: currATR,
                l5rRate: toxic.l5rRate
            )
            crowdTrapReading = crowd

            let htfBars = (candle.timeframe == .m5) ? await agg.closedBars(for: .m30) : nil
            setups = OTCStrategyEngine.evaluateAll(
                candles: bars,
                higherTFCandles: htfBars,
                timeframe: candle.timeframe,
                regime: regime,
                toxicReading: toxic,
                crowdTrap: crowd,
                verifiedExpirySlots: verifiedExpirySlots
            )
        }

        guard !setups.isEmpty else { return nil }

        let domContext = buildConsensusDOMContext(symbol: candle.symbol, nowEpoch: candle.openTime + Double(candle.timeframe.rawValue))
        let preliminaryHorizon = setups[0].requestedExpiry.resolved(against: verifiedExpirySlots)
        let payoutDec = info?.payoutDecimal(for: preliminaryHorizon) ?? (defaultPayoutPct / 100.0)
        let payoutFloor = pairConfig.marketKind == .otc ? 0.82 : 0.80
        guard payoutDec >= payoutFloor else { return nil }

        let resolvedStats: PooledCalibrationStats?
        if let provided = calibrationStats {
            resolvedStats = provided
        } else if let lookup = calibrationLookup {
            let pKey = PooledStrategyKey(strategyID: setups[0].strategyID, marketKind: pairConfig.marketKind, expiryHorizon: preliminaryHorizon, entryMode: .nextCandle)
            resolvedStats = await lookup(pKey)
        } else {
            resolvedStats = nil
        }

        let baseCal = StatisticalCalibration.calibrate(CalibrationInput(
            labOOSWinRate: labOOSWinRate,
            labOOSTrades: labOOSTrades,
            forwardWins: resolvedStats?.wins ?? 0,
            forwardNonTie: resolvedStats?.totalNonTie ?? 0,
            payoutDecimal: payoutDec
        ))

        let roundReclaimDir: TradeDirection? = {
            if case .stopHuntReclaim(_, let dir) = psychology.psychologicalLevelStatus { return dir }
            return nil
        }()
        let climaxDir: TradeDirection? = psychology.exhaustionClimaxScore >= 65.0 ? psychology.directionalBias : nil

        let verdict = SignalConsensusEngine.evaluate(ConsensusEvaluationInput(
            setups: setups,
            marketKind: pairConfig.marketKind,
            calibratedWinProb: baseCal.calibratedWinProb,
            payoutDecimal: payoutDec,
            payoutFloor: payoutFloor,
            atr14: currATR,
            wsReferencePrice: candle.close,
            verifiedExpirySlots: verifiedExpirySlots,
            math: ConsensusMathContext(
                regime: regime,
                permutationEntropy: mathSnap.entropy.permutationEntropy,
                kalmanAcceleration: mathSnap.kalman3.acceleration,
                garchVolatilityRatio: mathSnap.rangeVolatility.volatilityExpansionRatio
            ),
            psychology: ConsensusPsychologyContext(
                crowdTrap: crowdTrapReading,
                isHerdTrapAgainstCall: psychology.isVetoed(for: .call, hasSweepReclaim: false).0,
                isHerdTrapAgainstPut: psychology.isVetoed(for: .put, hasSweepReclaim: false).0,
                roundNumberReclaimDirection: roundReclaimDir,
                climaxExhaustionDirection: climaxDir,
                traderFatigueScore: min(1.0, psychology.traderReadinessPenalty / 25.0),
                isUnderCautionMode: isCautionMode
            ),
            dom: domContext
        ))
        guard let setup = verdict.selectedSetup else { return nil }

        let effectiveHorizon = verdict.recommendedExpiry.resolved(against: verifiedExpirySlots)
        let entryEpoch = candle.openTime + Double(candle.timeframe.rawValue)
        let expiryEpoch = entryEpoch + Double(effectiveHorizon.rawValue)

        if BinaryExpiryCalculator.crossesLiveFXRolloverBlackout(
            entryServerEpoch: entryEpoch,
            expiryServerEpoch: expiryEpoch,
            marketKind: pairConfig.marketKind,
            horizon: effectiveHorizon
        ) {
            return nil
        }

        let finalPayoutDec = info?.payoutDecimal(for: effectiveHorizon) ?? payoutDec
        guard finalPayoutDec >= payoutFloor else { return nil }

        let finalWinProb = verdict.bayesianWinProbability
        let expectedValue = finalWinProb * finalPayoutDec - (1.0 - finalWinProb)
        let promotion = resolvedStats?.promotionStatus ?? .shadowOnly
        let isQuarantined = (resolvedStats?.isCoolingDownQuarantine ?? false) || (resolvedStats?.isAutoMuted ?? false)
        let allowedForAccount: Bool = isDemoMode
            ? ((promotion == .demoForwardTesting || promotion == .realEligible) && !isQuarantined)
            : (promotion == .realEligible && !isQuarantined)
        let isShadowOnly = !allowedForAccount || (expectedValue < minRequiredEV)
        let rankScore = expectedValue * (1.0 - 0.50 * (toxicScore / 100.0)) * regime.regimeWeight * (verdict.convictionScore / 100.0)

        let bucket = StrategyBucketKey(
            symbol: candle.symbol,
            marketKind: pairConfig.marketKind,
            signalTimeframe: candle.timeframe,
            expiryHorizon: effectiveHorizon,
            strategyID: setup.strategyID,
            entryMode: .nextCandle
        )

        let rollingWR: Double? = {
            guard let st = resolvedStats, st.trailing20Count > 0 else { return nil }
            return Double(st.trailing20Wins) / Double(st.trailing20Count)
        }()
        let consensusLabel = "\(verdict.agreeingStrategies.count)/\(verdict.agreeingStrategies.count + verdict.conflictingStrategies.count) aligned (\(Int(round(verdict.convictionScore)))%)"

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
            payoutDecimal: finalPayoutDec,
            setupQualityScore: setup.setupQualityScore,
            calibratedWinProb: finalWinProb,
            expectedValue: expectedValue,
            toxicScore: toxicScore,
            ouHalfLifeBars: regime.ouHalfLifeBars,
            rollingBucketWinRate: rollingWR,
            rollingBucketSampleCount: resolvedStats?.totalNonTie ?? 0,
            regime: regime,
            rankScore: rankScore,
            promotionStatus: promotion,
            isShadowOnly: isShadowOnly,
            convictionScore: verdict.convictionScore,
            consensusSummary: consensusLabel,
            psychologyScore: psychology.overallPsychologyScore,
            domVerified: domContext.isAvailable && verdict.domConfirmationScore >= 60.0,
            isCandleLocked: true
        )
    }

    public func runManualScan(
        symbol: String,
        freshDOMSnapshot: DOMMarketSnapshot?,
        nowServerEpoch: TimeInterval
    ) async -> ManualScanResult {
        if let fresh = freshDOMSnapshot { updateDOMSnapshot(fresh) }
        let domSnap = freshDOMSnapshot ?? latestDOMSnapshot
        let normSym = QuotexFrameParser.normalizeSymbol(symbol)
        let info = instrumentsBySymbol[symbol] ?? instrumentsBySymbol[normSym]
        let pairCfg = selectedPairs.first(where: { $0.symbol == symbol || QuotexFrameParser.normalizeSymbol($0.symbol) == normSym })
        let marketKind: MarketKind = pairCfg?.marketKind
            ?? info?.marketKind
            ?? ((domSnap?.isOTC == true || normSym.lowercased().hasSuffix("_otc")) ? .otc : .live)
        let displayName = pairCfg?.displayName ?? info?.displayName ?? domSnap?.activeAssetName ?? symbol
        let timeframe: Timeframe = pairCfg?.enabledTimeframes.sorted { $0.rawValue < $1.rawValue }.first ?? .m1

        let latestTick = latestTickBySymbol[symbol] ?? latestTickBySymbol[normSym]
        let domValidation = domSnap.map {
            domValidator.validate(
                snapshot: $0,
                activeChartSymbol: symbol,
                latestTick: latestTick,
                instrument: info,
                expectedIsDemo: isDemoMode
            )
        }

        let domSummary = ManualScanDOMSummary(
            domPrice: domSnap?.displayedPrice,
            wsPriceDelta: {
                guard let dp = domSnap?.displayedPrice, let wp = latestTick?.price else { return nil }
                return dp - wp
            }(),
            domPayoutPct: domSnap?.payoutPercent ?? info?.turboPayoutPct,
            domTimerSeconds: domSnap?.expirySecondsRemaining,
            sentimentPct: domSnap?.sentimentCallRatio.map { $0 * 100.0 },
            accountMode: (domSnap?.accountMode.rawValue ?? (isDemoMode ? "demo" : "live")).uppercased(),
            selectorHealthPct: (domSnap?.selectorHealthScore ?? 0.0) * 100.0
        )

        let agg = aggregators[symbol] ?? aggregators[normSym]
        let bars = await agg?.closedBars(for: timeframe) ?? []
        let forming = await agg?.formingCandle(for: timeframe)
        let currentCandleOpen = forming?.openTime ?? (floor(nowServerEpoch / Double(timeframe.rawValue)) * Double(timeframe.rawValue))
        let secToClose = max(0, Int(ceil((currentCandleOpen + Double(timeframe.rawValue)) - nowServerEpoch)))

        guard bars.count >= 30 else {
            return ManualScanResult(
                symbol: symbol,
                displayName: displayName,
                marketKind: marketKind,
                timeframe: timeframe,
                verdict: .noTrade(reasons: [
                    "Insufficient closed candles (\(bars.count)/30 minimum; 200 recommended for full regime).",
                    "Keep chart open on \(displayName) to accumulate live ticks or history."
                ]),
                convictionScore: 0,
                calibratedEV: 0,
                recommendedExpiry: timeframe == .m1 ? .s60 : .s300,
                isCandleLocked: false,
                secondsToCandleClose: secToClose,
                agreeingStrategies: [],
                conflictingStrategies: [],
                mathSummary: ManualScanMathSummary(entropy: 1.0, hurst: 0.5, kalmanVelocity: 0, kalmanAcceleration: 0, ouHalfLifeBars: nil, garchVolRatio: 1.0),
                psychologySummary: ManualScanPsychologySummary(psychologyScore: 50, herdTrapPct: 0, roundNumberStatus: "Insufficient data", sessionTag: marketKind == .otc ? "OTC Synthetic" : "Live Session"),
                domSummary: domSummary
            )
        }

        let regime = RegimeClassifier.evaluate(candles: bars, timeframe: timeframe, marketKind: marketKind)
        let mathSnap = AdvancedQuantMath.evaluateSnapshot(candles: bars, timeframe: timeframe)
        let atrSeries = VectorIndicators.atrSeries(candles: bars, period: 14)
        let currATR = atrSeries.last ?? 1e-5
        let crowdRatio = domSnap?.sentimentCallRatio ?? sentimentBySymbol[symbol] ?? sentimentBySymbol[normSym]
        let psychology = MarketPsychologyEngine.evaluate(
            candles: bars,
            regime: regime,
            marketKind: marketKind,
            crowdCallRatio: crowdRatio,
            atr14: currATR,
            consecutiveLosses: consecutiveLosses,
            reflexLagMs: recentReflexLagMs
        )

        let mathSummary = ManualScanMathSummary(
            entropy: mathSnap.entropy.permutationEntropy,
            hurst: regime.hurstH2,
            kalmanVelocity: mathSnap.kalman3.velocity,
            kalmanAcceleration: mathSnap.kalman3.acceleration,
            ouHalfLifeBars: regime.ouHalfLifeBars,
            garchVolRatio: mathSnap.rangeVolatility.volatilityExpansionRatio
        )

        let roundStatusText: String = {
            switch psychology.psychologicalLevelStatus {
            case .clear: return "Clear"
            case .magnetPinRisk(let lvl): return "Pin Risk @ \(MarketPsychologyEngine.formatLevel(lvl))"
            case .stopHuntReclaim(let lvl, let dir): return "Reclaim \(dir.rawValue.uppercased()) @ \(MarketPsychologyEngine.formatLevel(lvl))"
            }
        }()

        let psychSummary = ManualScanPsychologySummary(
            psychologyScore: psychology.overallPsychologyScore,
            herdTrapPct: psychology.herdTrapRisk,
            roundNumberStatus: roundStatusText,
            sessionTag: psychology.sessionPsychologyTag
        )

        if let existingLock = await stabilityGuard.lockedDirection(symbol: symbol, timeframe: timeframe, candleOpenTime: currentCandleOpen) {
            return ManualScanResult(
                symbol: symbol,
                displayName: displayName,
                marketKind: marketKind,
                timeframe: timeframe,
                verdict: existingLock == .call ? .call : .put,
                convictionScore: max(72.0, mathSnap.quantEdgeScore),
                calibratedEV: 0.04,
                recommendedExpiry: timeframe == .m1 ? .s60 : .s300,
                isCandleLocked: true,
                secondsToCandleClose: secToClose,
                agreeingStrategies: ["Candle Anti-Flip Lock Active"],
                conflictingStrategies: [],
                mathSummary: mathSummary,
                psychologySummary: psychSummary,
                domSummary: domSummary
            )
        }

        let setups: [RawStrategySetup]
        var crowdTrapReading: CrowdTrapReading?
        var isCaution = false
        let payoutPct = domSnap?.payoutPercent ?? info?.turboPayoutPct ?? (marketKind == .otc ? 85.0 : 82.0)

        if marketKind == .live {
            let htfBars = await agg?.closedBars(for: .m30)
            setups = LiveStrategyEngine.evaluateAll(candles: bars, higherTFCandles: htfBars, timeframe: timeframe, regime: regime, verifiedExpirySlots: verifiedExpirySlots)
        } else {
            let jitterCV = await agg?.tickJitterCV() ?? 0.0
            let toxic = await toxicRadar.evaluate(symbol: symbol, recentCandles: bars, chop14: regime.chop14, tickJitterCV: jitterCV, currentTurboPayoutPct: payoutPct, nowTimestamp: nowServerEpoch)
            isCaution = toxic.band == .caution
            let crowd = OTCCrowdTrapShield.evaluate(symbol: symbol, payoutDecimal: payoutPct / 100.0, crowdCallRatio: crowdRatio, currentPrice: bars.last?.close ?? 0, atr14: currATR, l5rRate: toxic.l5rRate)
            crowdTrapReading = crowd
            let htfBars = await agg?.closedBars(for: .m30)
            setups = OTCStrategyEngine.evaluateAll(candles: bars, higherTFCandles: htfBars, timeframe: timeframe, regime: regime, toxicReading: toxic, crowdTrap: crowd, verifiedExpirySlots: verifiedExpirySlots)
        }

        let domContext = buildConsensusDOMContext(symbol: symbol, nowEpoch: nowServerEpoch)
        let roundReclaimDir: TradeDirection? = {
            if case .stopHuntReclaim(_, let d) = psychology.psychologicalLevelStatus { return d }
            return nil
        }()

        let verdict = SignalConsensusEngine.evaluate(ConsensusEvaluationInput(
            setups: setups,
            marketKind: marketKind,
            calibratedWinProb: 0.56,
            payoutDecimal: payoutPct / 100.0,
            payoutFloor: marketKind == .otc ? 0.82 : 0.80,
            atr14: currATR,
            wsReferencePrice: latestTick?.price ?? bars.last?.close ?? 0,
            verifiedExpirySlots: verifiedExpirySlots,
            math: ConsensusMathContext(
                regime: regime,
                permutationEntropy: mathSnap.entropy.permutationEntropy,
                kalmanAcceleration: mathSnap.kalman3.acceleration,
                garchVolatilityRatio: mathSnap.rangeVolatility.volatilityExpansionRatio
            ),
            psychology: ConsensusPsychologyContext(
                crowdTrap: crowdTrapReading,
                isHerdTrapAgainstCall: psychology.isVetoed(for: .call, hasSweepReclaim: false).0,
                isHerdTrapAgainstPut: psychology.isVetoed(for: .put, hasSweepReclaim: false).0,
                roundNumberReclaimDirection: roundReclaimDir,
                climaxExhaustionDirection: psychology.exhaustionClimaxScore >= 65 ? psychology.directionalBias : nil,
                traderFatigueScore: min(1.0, psychology.traderReadinessPenalty / 25.0),
                isUnderCautionMode: isCaution
            ),
            dom: domContext
        ))

        var reasons = verdict.vetoReasons
        if let domVal = domValidation, domVal.hasBlockingDivergence {
            reasons.append(contentsOf: domVal.warnings.filter { $0.severity == .critical }.map(\.message))
        }

        let scanVerdict: ManualScanVerdict
        var isLocked = false
        if let dir = verdict.direction, reasons.isEmpty {
            let lockDecision = await stabilityGuard.evaluateAndLock(
                symbol: symbol,
                timeframe: timeframe,
                candleOpenTime: currentCandleOpen,
                direction: dir,
                phase: .manualScan,
                qualityScore: verdict.convictionScore,
                nowServerEpoch: nowServerEpoch,
                commitAsEmitted: true
            )
            if lockDecision.isApproved {
                scanVerdict = dir == .call ? .call : .put
                isLocked = true
            } else {
                scanVerdict = .noTrade(reasons: ["Anti-flip lock active for this candle — wait for next candle close."])
            }
        } else {
            if reasons.isEmpty {
                reasons.append("No high-conviction strategy setup on current candle.")
            }
            scanVerdict = .noTrade(reasons: reasons)
        }

        let ev = verdict.bayesianWinProbability * (payoutPct / 100.0) - (1.0 - verdict.bayesianWinProbability)
        return ManualScanResult(
            symbol: symbol,
            displayName: displayName,
            marketKind: marketKind,
            timeframe: timeframe,
            verdict: scanVerdict,
            convictionScore: verdict.convictionScore,
            calibratedEV: ev,
            recommendedExpiry: verdict.recommendedExpiry,
            isCandleLocked: isLocked,
            secondsToCandleClose: secToClose,
            agreeingStrategies: verdict.agreeingStrategies.map(\.displayTitle),
            conflictingStrategies: verdict.conflictingStrategies.map(\.displayTitle),
            mathSummary: mathSummary,
            psychologySummary: psychSummary,
            domSummary: domSummary
        )
    }

    private func buildConsensusDOMContext(symbol: String, nowEpoch: TimeInterval) -> ConsensusDOMContext {
        guard let snap = latestDOMSnapshot else { return .unavailable }
        let age = max(0.0, nowEpoch - snap.domTimestamp)
        return ConsensusDOMContext(
            isAvailable: snap.selectorHealthScore >= 0.25,
            isMarketOpen: !snap.isMarketClosedBannerVisible && !snap.isConnectionWarningVisible,
            domPrice: snap.displayedPrice,
            domPayoutDecimal: snap.payoutPercent.map { $0 / 100.0 },
            domCallSentimentRatio: snap.sentimentCallRatio,
            staleAgeSeconds: age
        )
    }
}
