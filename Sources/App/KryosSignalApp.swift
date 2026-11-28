import SwiftUI
import AVFoundation
import WebKit

@MainActor
public final class KryosAppState: ObservableObject {
    public let bootstrap: DatabaseBootstrap
    public let marketStore: MarketDataStore
    public let shadowStore: ShadowSignalStore
    public let realLedger: LedgerStore<RealMode>
    public let demoLedger: LedgerStore<DemoMode>
    public let backupService: BackupExportService

    public let configStore: ProtocolConfigStore
    public let frameParser: QuotexFrameParser
    public let healthMonitor: TelemetryHealthMonitor
    public let clockSync: ServerClockSync
    public let externalFeeds: ExternalFeedsClient
    public let paginator: DeepHistoryPaginator
    public let orchestrator: SignalOrchestrator
    public let realRiskGuard: SessionRiskGuard<LedgerStore<RealMode>>
    public let demoRiskGuard: SessionRiskGuard<LedgerStore<DemoMode>>
    public let lagProfiler: ExecutionLagProfiler
    public let walkForwardEngine: WalkForwardEngine
    public let signingScheduler: SigningReminderScheduler

    public let thermalMonitor: ThermalBudgetMonitor
    public let audioCoordinator: AudioLifecycleCoordinator
    public let feedbackEngine: AlertFeedbackEngine
    public let pipCoordinator: PiPHUDCoordinator
    public let bridgeController: QuotexBridgeController
    public let socketActor: QuotexSocketActor

    @Published public var disclosureAccepted: Bool = false
    @Published public var isDemoMode: Bool = true
    @Published public var scanMode: ScanMode = .focus
    @Published public var selectedPairs: [SelectedPairConfig] = []
    @Published public var instruments: [InstrumentInfo] = []
    @Published public var activeChartSymbol: String = "EURUSD_otc"
    @Published public var protocolConfig: ProtocolConfig = ProtocolConfig()
    @Published public var hudModel: HUDRenderModel
    @Published public var healthState: TelemetryHealthState = .healthy
    @Published public var riskState: SessionRiskState = .active(recommendedStakeFraction: 0.02)
    @Published public var latestCandidate: SignalCandidate?
    @Published public var disciplineReport: DisciplineTaxReport = DisciplineTaxReport(
        systemFollowedCount: 0, systemFollowedWins: 0, systemFollowedPnL: 0,
        offSignalFOMOCount: 0, offSignalFOMOWins: 0, offSignalFOMOPnL: 0,
        hesitationMissCount: 0, netDisciplineTaxDollars: 0
    )
    @Published public var pooledStats: [PooledCalibrationStats] = []
    @Published public var signingDaysRemaining: Double = 7.0
    @Published public var isAlertPausedForAccountSwitch: Bool = false
    @Published public var sparklinesBySymbol: [String: [Double]] = [:]

    @Published public var manualScanState: ManualScanRunState = .idle
    @Published public var presentedManualScanResult: ManualScanResult?
    @Published public var domTelemetryStatus: DOMTelemetryStatus = DOMTelemetryStatus()

    private var countdownTask: Task<Void, Never>?
    private var latestCountdownSeconds: Int?

    public init() {
        let db = try! DatabaseBootstrap()
        self.bootstrap = db
        self.marketStore = MarketDataStore(pool: db.marketPool)
        self.shadowStore = ShadowSignalStore(pool: db.shadowPool)
        self.realLedger = LedgerStore<RealMode>(pool: db.realLedgerPool)
        self.demoLedger = LedgerStore<DemoMode>(pool: db.demoLedgerPool)
        self.backupService = BackupExportService(bootstrap: db)

        self.configStore = ProtocolConfigStore()
        self.frameParser = QuotexFrameParser()
        self.healthMonitor = TelemetryHealthMonitor()
        self.clockSync = ServerClockSync()
        self.externalFeeds = ExternalFeedsClient()
        self.paginator = DeepHistoryPaginator()
        self.orchestrator = SignalOrchestrator(healthMonitor: healthMonitor, externalFeeds: externalFeeds)
        self.realRiskGuard = SessionRiskGuard(ledger: realLedger)
        self.demoRiskGuard = SessionRiskGuard(ledger: demoLedger)
        self.lagProfiler = ExecutionLagProfiler()
        self.walkForwardEngine = WalkForwardEngine(marketPool: db.marketPool)
        self.signingScheduler = SigningReminderScheduler(marketStore: marketStore)

        self.thermalMonitor = ThermalBudgetMonitor()
        self.audioCoordinator = AudioLifecycleCoordinator()
        self.feedbackEngine = AlertFeedbackEngine(audioCoordinator: audioCoordinator)
        self.pipCoordinator = PiPHUDCoordinator()

        self.hudModel = HUDRenderModel(
            accountIsDemo: true,
            connectionIsLive: false,
            healthState: .healthy,
            scanMode: .focus,
            scanningSummaryLabel: "Focus: Waiting for chart",
            activeSymbol: "EURUSD_otc",
            activeTickSource: .sniffer,
            armingState: .scanning,
            riskState: .active(recommendedStakeFraction: 0.02),
            countdownSeconds: nil,
            expiryMismatchWarning: false
        )

        let sinkBox = EventSinkBox()
        self.bridgeController = QuotexBridgeController(
            initialHost: "qxbroker.com",
            frameParser: frameParser,
            configStore: configStore,
            onEvents: { events in await sinkBox.send(events) }
        )
        self.socketActor = QuotexSocketActor(
            frameParser: frameParser,
            onEvents: { events in await sinkBox.send(events) }
        )

        sinkBox.set { [weak self] events in
            await self?.handlePassiveEvents(events)
        }

        Task { await self.bootstrapAsync() }
    }

    private func bootstrapAsync() async {
        try? await marketStore.pruneExpiredCandles()
        let accepted = (try? await marketStore.hasAcceptedDisclosure()) ?? false
        let loadedConfig = (try? await marketStore.loadProtocolConfig()) ?? ProtocolConfig()
        let loadedPairs = (try? await marketStore.loadSelectedPairs()) ?? []
        let daysLeft = await signingScheduler.daysRemaining()

        await configStore.replaceConfig(loadedConfig)
        await configStore.setPersistenceCallback { [marketStore] updated in
            try? await marketStore.saveProtocolConfig(updated)
        }
        await frameParser.updateConfig(loadedConfig)
        await clockSync.startNetworkPathGuard()
        try? await realRiskGuard.hydrateFromLedger()
        try? await demoRiskGuard.hydrateFromLedger()

        self.disclosureAccepted = accepted
        self.protocolConfig = loadedConfig
        self.selectedPairs = loadedPairs
        self.signingDaysRemaining = daysLeft
        if let first = loadedPairs.first { self.activeChartSymbol = first.symbol }

        await orchestrator.updateScanConfiguration(
            scanMode: scanMode,
            selectedPairs: selectedPairs,
            intrabarMasterEnabled: protocolConfig.enableExperimentalCurrentCandle,
            verifiedExpirySlots: protocolConfig.verifiedExpirySlots
        )
        await seedSelectedPairsFromStore()
        await refreshAuditSummaries()
        startCountdownLoop()
        bridgeController.switchMirrorHost(loadedConfig.activeMirrorHost)
    }

    private func seedSelectedPairsFromStore() async {
        for pair in selectedPairs {
            for tf in pair.enabledTimeframes {
                if let bars = try? await marketStore.fetchCandles(symbol: pair.symbol, timeframe: tf, limit: 300),
                   !bars.isEmpty {
                    await orchestrator.seedHistory(symbol: pair.symbol, timeframe: tf, bars: bars)
                }
            }
        }
    }

    private func startCountdownLoop() {
        countdownTask?.cancel()
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { break }
                let nowServer = await self.clockSync.currentServerTime() ?? Date().timeIntervalSince1970
                _ = await self.orchestrator.armingFSM.expireWindowIfNeeded(nowServerEpoch: nowServer)
                self.rebuildHUDModel()
            }
        }
    }

    public func acceptDisclosure() {
        disclosureAccepted = true
        Task {
            try? await marketStore.markDisclosureAccepted()
            await signingScheduler.markRefreshedToday()
            self.signingDaysRemaining = await signingScheduler.daysRemaining()
        }
    }

    public func triggerManualScan(symbol: String? = nil) {
        guard manualScanState.canTriggerScan else { return }
        let targetSymbol = symbol ?? activeChartSymbol
        manualScanState = .scanning(symbol: targetSymbol)

        Task {
            let freshDOM = await bridgeController.captureDOMSnapshot()
            if let snap = freshDOM { self.applyDOMStatus(snap) }
            let nowServer = await clockSync.currentServerTime() ?? Date().timeIntervalSince1970
            let result = await orchestrator.runManualScan(
                symbol: targetSymbol,
                freshDOMSnapshot: freshDOM,
                nowServerEpoch: nowServer
            )
            self.presentedManualScanResult = result
            self.startManualScanCooldown(seconds: 4)
        }
    }

    private func startManualScanCooldown(seconds: Int) {
        Task {
            for remaining in stride(from: seconds, through: 1, by: -1) {
                self.manualScanState = .cooldown(remainingSeconds: remaining)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self.manualScanState = .idle
        }
    }

    private func applyDOMStatus(_ snap: DOMMarketSnapshot) {
        self.domTelemetryStatus = DOMTelemetryStatus(
            isConnected: true,
            selectorHealthPct: snap.selectorHealthScore * 100.0,
            activeDomSymbol: snap.normalizedSymbol ?? snap.activeAssetName,
            domPayoutPct: snap.payoutPercent,
            accountMode: snap.accountMode.rawValue.uppercased(),
            lastUpdated: Date()
        )
    }

    public func switchAccountMode(toDemo: Bool) {
        guard toDemo != isDemoMode else { return }
        isAlertPausedForAccountSwitch = true
        isDemoMode = toDemo
        Task {
            await orchestrator.setAccountMode(isDemo: toDemo)
            let serverNow = await clockSync.currentServerTime()
            let newRisk: SessionRiskState = toDemo
                ? await demoRiskGuard.currentState(nowServerEpoch: serverNow, healthState: healthState)
                : await realRiskGuard.currentState(nowServerEpoch: serverNow, healthState: healthState)
            self.riskState = newRisk
            self.rebuildHUDModel()
            await refreshAuditSummaries()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.isAlertPausedForAccountSwitch = false
        }
    }

    public func updateScanMode(_ mode: ScanMode) {
        scanMode = mode
        Task {
            await orchestrator.updateScanConfiguration(
                scanMode: mode,
                selectedPairs: selectedPairs,
                intrabarMasterEnabled: protocolConfig.enableExperimentalCurrentCandle,
                verifiedExpirySlots: protocolConfig.verifiedExpirySlots
            )
            if mode == .focus { await socketActor.disconnect() }
            self.rebuildHUDModel()
        }
    }

    public func togglePairSelection(_ info: InstrumentInfo) {
        if let idx = selectedPairs.firstIndex(where: { $0.symbol == info.symbol }) {
            let removed = selectedPairs.remove(at: idx)
            Task {
                await orchestrator.removeSelectedPair(symbol: removed.symbol)
                try? await marketStore.saveSelectedPairs(selectedPairs)
                await shadowStore.updateSelectedSymbolsForHolm(Set(selectedPairs.map(\.symbol)))
                self.rebuildHUDModel()
            }
        } else if selectedPairs.count < 5 {
            let cfg = SelectedPairConfig(
                symbol: info.symbol,
                displayName: info.displayName,
                marketKind: info.marketKind,
                sortOrder: selectedPairs.count,
                enabledTimeframes: [.m1, .m5]
            )
            selectedPairs.append(cfg)
            Task {
                await orchestrator.updateScanConfiguration(
                    scanMode: scanMode,
                    selectedPairs: selectedPairs,
                    intrabarMasterEnabled: protocolConfig.enableExperimentalCurrentCandle,
                    verifiedExpirySlots: protocolConfig.verifiedExpirySlots
                )
                await seedSelectedPairsFromStore()
                try? await marketStore.saveSelectedPairs(selectedPairs)
                await shadowStore.updateSelectedSymbolsForHolm(Set(selectedPairs.map(\.symbol)))
                self.rebuildHUDModel()
            }
        }
    }

    public func saveSelectedPairsOrderAndSettings() {
        for i in selectedPairs.indices { selectedPairs[i].sortOrder = i }
        Task {
            await orchestrator.updateScanConfiguration(
                scanMode: scanMode,
                selectedPairs: selectedPairs,
                intrabarMasterEnabled: protocolConfig.enableExperimentalCurrentCandle,
                verifiedExpirySlots: protocolConfig.verifiedExpirySlots
            )
            try? await marketStore.saveSelectedPairs(selectedPairs)
            self.rebuildHUDModel()
        }
    }

    public func refreshAuditSummaries() async {
        let fills: [PassiveFillRecord] = isDemoMode
            ? ((try? await demoLedger.fetchSettledFills()) ?? [])
            : ((try? await realLedger.fetchSettledFills()) ?? [])
        let shadows = (try? await shadowStore.fetchAllSignals()) ?? []
        self.disciplineReport = DisciplineAuditor.audit(settledFills: fills, shadowSignals: shadows)

        let keys = (try? await shadowStore.fetchAllPooledKeys()) ?? []
        var stats: [PooledCalibrationStats] = []
        for k in keys {
            if let st = try? await shadowStore.pooledCalibrationStats(for: k) { stats.append(st) }
        }
        self.pooledStats = stats
    }

    public func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            audioCoordinator.deactivateForForegroundSplitDeck()
        case .background:
            if pipCoordinator.isPiPActive { audioCoordinator.activateForPiP() }
        default:
            break
        }
    }

    private func handlePassiveEvents(_ events: [QXPassiveEvent]) async {
        let nowMono = ServerClockSync.currentMonotonicSeconds()
        for event in events {
            switch event {
            case .authenticated(_, let demo):
                await healthMonitor.recordAuthenticated(at: nowMono)
                if demo != isDemoMode { switchAccountMode(toDemo: demo) }

            case .instrumentsList(let list):
                await healthMonitor.recordValidInstrumentsList(at: nowMono)
                await orchestrator.updateInstruments(list)
                self.instruments = list

            case .activeChartSymbolChanged(let symbol):
                let norm = QuotexFrameParser.normalizeSymbol(symbol)
                self.activeChartSymbol = norm.isEmpty ? symbol : norm
                _ = await orchestrator.armingFSM.handlePairChanged(newActiveSymbol: self.activeChartSymbol)

            case .depthSentimentUpdated(let symbol, let callRatio):
                await orchestrator.updateSentiment(symbol: symbol, callRatio: callRatio)

            case .domSnapshot(let snapshot):
                applyDOMStatus(snapshot)
                await orchestrator.updateDOMSnapshot(snapshot)

            case .tick(let tick):
                await clockSync.ingestTick(serverTimestamp: tick.serverTimestamp, monotonicArrivalSec: tick.monotonicArrivalSec)
                var series = sparklinesBySymbol[tick.symbol] ?? []
                series.append(tick.price)
                if series.count > 40 { series.removeFirst(series.count - 40) }
                sparklinesBySymbol[tick.symbol] = series

                let minEV: Double = {
                    if case .cautionHalfSize(_, let reqEV) = riskState { return reqEV }
                    return 0.02
                }()
                let serverNow = await clockSync.currentServerTime() ?? tick.serverTimestamp
                let outcome = await orchestrator.ingestTickAndEvaluate(
                    tick,
                    nowServerEpoch: serverNow,
                    minRequiredEV: minEV,
                    calibrationLookup: { [shadowStore] key in try? await shadowStore.pooledCalibrationStats(for: key) }
                )
                if let sec = outcome.secondsToClose { self.latestCountdownSeconds = sec }
                if !outcome.newlyClosedCandles.isEmpty {
                    try? await marketStore.upsertCandles(outcome.newlyClosedCandles)
                    for closed in outcome.newlyClosedCandles {
                        try? await shadowStore.gradeExpiredSignals(
                            symbol: closed.symbol,
                            expiryTime: closed.openTime + Double(closed.timeframe.rawValue),
                            closePrice: closed.close
                        )
                    }
                }
                for cand in outcome.emittedCandidates {
                    try? await shadowStore.recordSignal(cand)
                    self.latestCandidate = cand
                }
                if let confirmed = outcome.confirmedSignal {
                    self.latestCandidate = confirmed
                    if !isAlertPausedForAccountSwitch && !confirmed.isShadowOnly {
                        if confirmed.direction == .call {
                            feedbackEngine.playCallConfirmed(symbol: confirmed.bucket.symbol)
                        } else {
                            feedbackEngine.playPutConfirmed(symbol: confirmed.bucket.symbol)
                        }
                    }
                }

            case .historyChunk(let symbol, let tf, _, let bars):
                let serverNow = await clockSync.currentServerTime() ?? Date().timeIntervalSince1970
                let closed = await paginator.filterClosedBars(bars, timeframe: tf, serverNow: serverNow)
                try? await marketStore.upsertCandles(closed)
                await orchestrator.seedHistory(symbol: symbol, timeframe: tf, bars: closed)

            case .orderOpened(let orderID, let symbol, let dir, let stake, let openTime, let expiryTime, let isDemo):
                await orchestrator.noteOrderOpened(orderID: orderID, symbol: symbol, direction: dir)
                if isDemo {
                    try? await demoLedger.recordPassiveFill(orderID: orderID, symbol: symbol, direction: dir, stake: stake, openTime: openTime, expiryTime: expiryTime)
                    _ = try? await demoRiskGuard.onPassiveOrderOpened(stake: stake, equity: 0, nowServerEpoch: openTime)
                } else {
                    try? await realLedger.recordPassiveFill(orderID: orderID, symbol: symbol, direction: dir, stake: stake, openTime: openTime, expiryTime: expiryTime)
                    _ = try? await realRiskGuard.onPassiveOrderOpened(stake: stake, equity: 0, nowServerEpoch: openTime)
                }
                if let lagSample = await lagProfiler.recordPassiveOrderOpened(
                    orderID: orderID, symbol: symbol, direction: dir, orderOpenTime: openTime, orderEntryPrice: latestCandidate?.entryReferencePrice ?? 0
                ) {
                    if isDemo {
                        try? await demoLedger.recordExecutionTelemetry(orderID: orderID, symbol: symbol, direction: dir, tapLagMs: lagSample.personalTapLagMs, entrySlippage: lagSample.personalEntrySlippage)
                    } else {
                        try? await realLedger.recordExecutionTelemetry(orderID: orderID, symbol: symbol, direction: dir, tapLagMs: lagSample.personalTapLagMs, entrySlippage: lagSample.personalEntrySlippage)
                    }
                }

            case .orderClosed(let orderID, let profit, let isWin, let isDemo):
                await orchestrator.noteOrderClosed(orderID: orderID)
                let serverNow = await clockSync.currentServerTime()
                if isDemo {
                    try? await demoLedger.settlePassiveFill(orderID: orderID, profit: profit, isWin: isWin)
                    self.riskState = (try? await demoRiskGuard.onPassiveOrderClosed(profit: profit, isWin: isWin, equity: 0, nowServerEpoch: serverNow)) ?? riskState
                } else {
                    try? await realLedger.settlePassiveFill(orderID: orderID, profit: profit, isWin: isWin)
                    self.riskState = (try? await realRiskGuard.onPassiveOrderClosed(profit: profit, isWin: isWin, equity: 0, nowServerEpoch: serverNow)) ?? riskState
                }
                await refreshAuditSummaries()

            case .engineIOPong(let rtt):
                await clockSync.ingestPingRTT(rtt)

            case .parseAnomaly(let eventName, let detail):
                if eventName == "instruments/list" {
                    await healthMonitor.recordInstrumentsSchemaFailure(detail)
                } else if eventName == "orders/opened" || eventName == "orders/close" {
                    await healthMonitor.recordOrderTelemetryFailure(detail, isDemo: isDemoMode)
                }

            default:
                break
            }
        }

        self.healthState = await healthMonitor.currentState()
        self.rebuildHUDModel()
    }

    public func rebuildHUDModel() {
        Task {
            let arming = await orchestrator.armingFSM.currentState()
            let reflex = await lagProfiler.reflexStatus()
            let summary: String = scanMode == .focus
                ? "Now scanning: \(activeChartSymbol)"
                : "Watchlist: \(min(selectedPairs.count, thermalMonitor.policy.maxActivePairs)) pair\(min(selectedPairs.count, thermalMonitor.policy.maxActivePairs) == 1 ? "" : "s")"
            let model = HUDRenderModel(
                accountIsDemo: isDemoMode,
                connectionIsLive: bridgeController.isConnected,
                healthState: healthState,
                scanMode: scanMode,
                scanningSummaryLabel: summary,
                activeSymbol: activeChartSymbol,
                activeTickSource: .sniffer,
                armingState: arming,
                riskState: riskState,
                countdownSeconds: latestCountdownSeconds,
                expiryMismatchWarning: false,
                reflexDriftAdvisory: reflex.advisoryBanner
            )
            self.hudModel = model
            pipCoordinator.updateModel(model)
        }
    }
}

public struct HiddenPiPLayerHost: UIViewRepresentable {
    public let displayLayer: AVSampleBufferDisplayLayer
    public func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isUserInteractionEnabled = false
        view.alpha = 0.01
        displayLayer.frame = view.bounds
        view.layer.addSublayer(displayLayer)
        return view
    }
    public func updateUIView(_ uiView: UIView, context: Context) {
        if displayLayer.superlayer !== uiView.layer { uiView.layer.addSublayer(displayLayer) }
    }
}

@main
public struct KryosSignalApp: App {
    @StateObject private var appState = KryosAppState()
    @Environment(\.scenePhase) private var scenePhase
    public init() {}

    public var body: some Scene {
        WindowGroup {
            ZStack {
                HiddenPiPLayerHost(displayLayer: appState.pipCoordinator.displayLayer)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                AppNavigationRoot()
                    .environmentObject(appState)
                    .environmentObject(appState.thermalMonitor)
                    .environmentObject(appState.pipCoordinator)
                    .environmentObject(appState.feedbackEngine)
                    .environmentObject(appState.bridgeController)
            }
            .preferredColorScheme(.dark)
            .onChange(of: scenePhase) { _, newPhase in appState.handleScenePhaseChange(newPhase) }
            .onChange(of: appState.thermalMonitor.policy) { _, newPolicy in
                appState.pipCoordinator.applyThermalTier(newPolicy.state)
                Task {
                    await appState.orchestrator.updateThermalPairCap(newPolicy.maxActivePairs)
                    if newPolicy.stopPiPAndAudio {
                        appState.audioCoordinator.deactivateForForegroundSplitDeck()
                        await appState.externalFeeds.disconnectSecondaryFeeds()
                    }
                }
            }
        }
    }
}

final class EventSinkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (@Sendable ([QXPassiveEvent]) async -> Void)?
    func set(_ newSink: @escaping @Sendable ([QXPassiveEvent]) async -> Void) { lock.lock(); sink = newSink; lock.unlock() }
    private func current() -> (@Sendable ([QXPassiveEvent]) async -> Void)? { lock.lock(); defer { lock.unlock() }; return sink }
    func send(_ events: [QXPassiveEvent]) async { if let current = current() { await current(events) } }
}
