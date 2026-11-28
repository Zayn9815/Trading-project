import SwiftUI

public struct ScannerDashboardView: View {
    @EnvironmentObject private var appState: KryosAppState
    @EnvironmentObject private var thermalMonitor: ThermalBudgetMonitor

    public let openSettings: () -> Void
    @State private var searchText = ""
    @State private var marketFilter: MarketKind = .otc
    @State private var chartPairToInspect: SelectedPairConfig?

    public init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
    }

    private var filteredInstruments: [InstrumentInfo] {
        appState.instruments.filter { info in
            info.marketKind == marketFilter &&
            (searchText.isEmpty || info.displayName.localizedCaseInsensitiveContains(searchText) || info.symbol.localizedCaseInsensitiveContains(searchText))
        }
        .sorted { $0.turboPayoutPct > $1.turboPayoutPct }
    }

    public var body: some View {
        ZStack {
            ArcticGlassTheme.atmosphereBackground(flatThermal: thermalMonitor.policy.disableBlurGlass)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerBar
                    liveDomTelemetryPill
                    controlsBar
                    pinnedWatchlistSection
                    allInstrumentsSection
                }
                .padding(16)
            }
        }
        .sheet(item: $chartPairToInspect) { pair in
            ChartModalView(pair: pair).environmentObject(appState)
        }
        .sheet(item: $appState.presentedManualScanResult) { scanResult in
            ManualScanResultSheet(
                result: scanResult,
                runState: appState.manualScanState,
                onRescan: { appState.triggerManualScan(symbol: scanResult.symbol) }
            )
            .environmentObject(thermalMonitor)
            .presentationDetents([.large, .medium])
            .presentationDragIndicator(.visible)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("SCANNER & WATCHLIST").font(.system(size: 11, weight: .heavy)).tracking(1.0).foregroundStyle(ArcticGlassTheme.iceCyan)
                Text("Thermal Cap: \(thermalMonitor.policy.maxActivePairs) Active Pairs").font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            Spacer()
            let scanState = appState.manualScanState
            Button { appState.triggerManualScan(symbol: nil) } label: {
                HStack(spacing: 5) {
                    if scanState.isScanning && scanState.scanningSymbol == appState.activeChartSymbol {
                        ProgressView().tint(ArcticGlassTheme.canvasTop).scaleEffect(0.7)
                    } else {
                        Image(systemName: "scope").font(.system(size: 12, weight: .bold))
                    }
                    Text(scanState.cooldownSeconds > 0 ? "Scan (\(scanState.cooldownSeconds)s)" : "Scan Active")
                        .font(.system(size: 11.5, weight: .heavy)).monospacedDigit()
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .foregroundStyle(scanState.canTriggerScan ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
                .background(Capsule().fill(scanState.canTriggerScan ? AnyShapeStyle(ArcticGlassTheme.callGradient) : AnyShapeStyle(ArcticGlassTheme.gaugeTrack)))
            }
            .buttonStyle(.plain)
            .disabled(!scanState.canTriggerScan)

            Button(action: openSettings) {
                Image(systemName: "gearshape.fill").font(.system(size: 18)).foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
    }

    private var liveDomTelemetryPill: some View {
        let dom = appState.domTelemetryStatus
        let statusColor: Color = !dom.isConnected
            ? ArcticGlassTheme.textMuted
            : (dom.selectorHealthPct >= 80 ? ArcticGlassTheme.callMint : (dom.selectorHealthPct >= 50 ? ArcticGlassTheme.armingAmber : ArcticGlassTheme.putCrimson))

        return HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 7, height: 7)
            Text(dom.isConnected ? "DOM LIVE" : "DOM STANDBY").font(.system(size: 10.5, weight: .heavy)).tracking(0.6).foregroundStyle(statusColor)
            if dom.isConnected {
                Text("Health \(Int(round(dom.selectorHealthPct)))%").font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.textPrimary)
                if let sym = dom.activeDomSymbol {
                    Text("• \(sym)").font(.system(size: 11, weight: .medium)).foregroundStyle(ArcticGlassTheme.textSecondary).lineLimit(1)
                }
                if let payout = dom.domPayoutPct {
                    Text("• \(Int(round(payout)))%").font(.system(size: 11, weight: .bold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.callMint)
                }
            } else {
                Text("Open Split-Deck chart to attach DOM reader").font(.system(size: 11, weight: .medium)).foregroundStyle(ArcticGlassTheme.textMuted).lineLimit(1)
            }
            Spacer()
            Text(dom.accountMode.uppercased())
                .font(.system(size: 9.5, weight: .heavy))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(ArcticGlassTheme.canvasTop)
                .background(Capsule().fill(dom.accountMode.uppercased() == "REAL" ? ArcticGlassTheme.callMint : ArcticGlassTheme.armingAmber))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .arcticGlassCard(cornerRadius: 12, thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
    }

    private var controlsBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(ArcticGlassTheme.textMuted)
                TextField("Search symbol (e.g. EURUSD)", text: $searchText).textFieldStyle(.plain).foregroundStyle(ArcticGlassTheme.textPrimary).autocorrectionDisabled()
            }
            .padding(10)
            .arcticGlassCard(cornerRadius: 12, thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)

            HStack(spacing: 10) {
                Picker("Market", selection: $marketFilter) {
                    Text("Live").tag(MarketKind.live)
                    Text("OTC").tag(MarketKind.otc)
                }.pickerStyle(.segmented)

                Picker("Mode", selection: Binding(get: { appState.scanMode }, set: { appState.updateScanMode($0) })) {
                    Text("Focus").tag(ScanMode.focus)
                    Text("Watchlist").tag(ScanMode.watchlist)
                }.pickerStyle(.segmented)
            }
        }
    }

    private var pinnedWatchlistSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("PINNED WATCHLIST (\(appState.selectedPairs.count)/5)").font(.system(size: 12, weight: .heavy)).tracking(0.8).foregroundStyle(ArcticGlassTheme.textSecondary)
                Spacer()
                if appState.selectedPairs.count > 1 {
                    Text("Use arrows to prioritize").font(.system(size: 11)).foregroundStyle(ArcticGlassTheme.textMuted)
                }
            }
            if appState.selectedPairs.isEmpty {
                Text("No pairs pinned yet. Toggle \"Scan this pair\" below to activate zero-waste per-pair aggregation.")
                    .font(.system(size: 13)).foregroundStyle(ArcticGlassTheme.textMuted).padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
            } else {
                ForEach(Array(appState.selectedPairs.enumerated()), id: \.element.id) { idx, pair in
                    watchlistCard(pair: pair, index: idx)
                }
            }
        }
    }

    private func watchlistCard(pair: SelectedPairConfig, index: Int) -> some View {
        let info = appState.instruments.first(where: { $0.symbol == pair.symbol })
        let points = appState.sparklinesBySymbol[pair.symbol] ?? []
        let isScanningThisPair = appState.manualScanState.scanningSymbol == pair.symbol

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ScoreRingGaugeView(score: pair.marketKind == .otc ? 22 : 80, size: 46, mode: pair.marketKind == .otc ? .toxicRadar : .quality)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(pair.displayName).font(.system(size: 15, weight: .bold)).foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text(pair.marketKind.rawValue.uppercased()).font(.system(size: 9.5, weight: .heavy))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(ArcticGlassTheme.badgeViolet.opacity(0.28))).foregroundStyle(ArcticGlassTheme.iceCyan)
                    }
                    Text("Turbo \(Int(info?.turboPayoutPct ?? 85))%  |  Sniffer").font(.system(size: 11.5, weight: .medium)).monospacedDigit().foregroundStyle(ArcticGlassTheme.textSecondary)
                }
                Spacer()
                if !thermalMonitor.policy.freezeSparklines && points.count >= 2 {
                    SparklineCanvas(points: points).frame(width: 54, height: 26)
                }
                HStack(spacing: 8) {
                    Button { appState.triggerManualScan(symbol: pair.symbol) } label: {
                        if isScanningThisPair {
                            ProgressView().tint(ArcticGlassTheme.callMint).scaleEffect(0.7).frame(width: 24, height: 24)
                        } else {
                            Image(systemName: "scope")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(appState.manualScanState.canTriggerScan ? ArcticGlassTheme.callMint : ArcticGlassTheme.textMuted)
                                .frame(width: 24, height: 24)
                                .background(Circle().fill(ArcticGlassTheme.callMint.opacity(appState.manualScanState.canTriggerScan ? 0.14 : 0.05)))
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!appState.manualScanState.canTriggerScan)

                    if index > 0 {
                        Button {
                            appState.selectedPairs.swapAt(index, index - 1)
                            appState.saveSelectedPairsOrderAndSettings()
                        } label: {
                            Image(systemName: "chevron.up").font(.system(size: 12, weight: .bold)).foregroundStyle(ArcticGlassTheme.textSecondary)
                        }
                    }
                    Button { chartPairToInspect = pair } label: {
                        Image(systemName: "chart.xyaxis.line").font(.system(size: 15, weight: .semibold)).foregroundStyle(ArcticGlassTheme.activeChipCyan)
                    }
                }
            }

            HStack(spacing: 6) {
                ForEach(Timeframe.allCases, id: \.self) { tf in
                    let enabled = pair.enabledTimeframes.contains(tf)
                    Button {
                        if let i = appState.selectedPairs.firstIndex(where: { $0.symbol == pair.symbol }) {
                            if enabled { appState.selectedPairs[i].enabledTimeframes.remove(tf) }
                            else { appState.selectedPairs[i].enabledTimeframes.insert(tf) }
                            appState.saveSelectedPairsOrderAndSettings()
                        }
                    } label: {
                        Text(tf.shortLabel)
                            .font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .foregroundStyle(enabled ? ArcticGlassTheme.textPrimary : ArcticGlassTheme.textMuted)
                            .background(Capsule().fill(enabled ? ArcticGlassTheme.activeChipCyan.opacity(0.18) : ArcticGlassTheme.gaugeTrack.opacity(0.5)).overlay(Capsule().strokeBorder(enabled ? ArcticGlassTheme.activeChipCyan.opacity(0.75) : .clear, lineWidth: 1)))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                let curAllowed = appState.protocolConfig.enableExperimentalCurrentCandle && pair.enabledTimeframes.contains { $0 != .m1 }
                Text(curAllowed ? "NEXT / CUR" : "NEXT ONLY").font(.system(size: 10, weight: .heavy)).foregroundStyle(curAllowed ? ArcticGlassTheme.armingAmber : ArcticGlassTheme.textSecondary)
            }

            if appState.protocolConfig.enableExperimentalCurrentCandle && pair.enabledTimeframes.contains(.m1) {
                Text("1m CUR Blocked: 30s lockout").font(.system(size: 10.5, weight: .medium)).foregroundStyle(ArcticGlassTheme.textMuted)
            }
        }
        .padding(14)
        .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
    }

    private var allInstrumentsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ALL INSTRUMENTS (\(filteredInstruments.count))").font(.system(size: 12, weight: .heavy)).tracking(0.8).foregroundStyle(ArcticGlassTheme.textSecondary)
            if filteredInstruments.isEmpty {
                Text("Waiting for passive instruments/list frame from Quotex WebView.")
                    .font(.system(size: 13)).foregroundStyle(ArcticGlassTheme.textMuted).padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
            } else {
                ForEach(filteredInstruments) { info in
                    let isSelected = appState.selectedPairs.contains { $0.symbol == info.symbol }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(info.displayName).font(.system(size: 14, weight: .semibold)).foregroundStyle(ArcticGlassTheme.textPrimary)
                            Text("Turbo \(Int(info.turboPayoutPct))%  |  Std \(Int(info.standardPayoutPct))%").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(ArcticGlassTheme.textSecondary)
                        }
                        Spacer()
                        Button { appState.togglePairSelection(info) } label: {
                            Text(isSelected ? "Scanning" : "Scan this pair")
                                .font(.system(size: 12, weight: .bold))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .foregroundStyle(isSelected ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textPrimary)
                                .background(Capsule().fill(isSelected ? AnyShapeStyle(ArcticGlassTheme.callGradient) : AnyShapeStyle(ArcticGlassTheme.gaugeTrack)))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .arcticGlassCard(cornerRadius: 14, thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
                }
            }
        }
    }
}

private struct SparklineCanvas: View {
    let points: [Double]
    var body: some View {
        Canvas { ctx, size in
            guard points.count >= 2, let minV = points.min(), let maxV = points.max() else { return }
            let span = max(maxV - minV, 1e-9)
            var path = Path()
            for (idx, val) in points.enumerated() {
                let x = size.width * CGFloat(idx) / CGFloat(points.count - 1)
                let y = size.height * (1.0 - CGFloat((val - minV) / span))
                if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.stroke(path, with: .color(ArcticGlassTheme.iceCyan), lineWidth: 1.5)
        }
    }
}
