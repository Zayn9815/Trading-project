import SwiftUI

/// Protocol Inspector Drawer:
/// - Live raw WebSocket frame ring buffer & TickSource badges
/// - Hot-editable mirror hosts, `instruments/list` column indices (1,2,5,14,18), DOM selectors, and `verifiedExpirySlots`
/// - v1.4 OTC "Flat vs. In-Trade" L5R Forensics (gated behind "Collecting sample (X/50)" below 50)
/// - Interactive Day-1 iPhone Protocol Spike Checklist (a–g).
public struct ProtocolInspectorDrawer: View {
    @EnvironmentObject private var appState: KryosAppState
    @Environment(\.dismiss) private var dismiss

    @State private var rawFrames: [RawFrameEntry] = []
    @State private var checklist: [SpikeChecklistItem] = []
    @State private var l5rForensics: OTCL5RForensicsReport?
    @State private var newMirrorHost: String = ""

    public init() {}

    public var body: some View {
        NavigationStack {
            ZStack {
                ArcticGlassTheme.canvasTop.ignoresSafeArea()

                List {
                    // v1.4 OTC Flat vs. In-Trade L5R Forensics
                    Section("OTC Flat vs. In-Trade L5R Forensics (\(appState.activeChartSymbol))") {
                        if let rep = l5rForensics {
                            HStack {
                                Text("Status")
                                Spacer()
                                Text(rep.statusLabel)
                                    .font(.system(size: 12.5, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(rep.isSampleSufficient ? ArcticGlassTheme.iceCyan : ArcticGlassTheme.armingAmber)
                            }
                            if rep.isSampleSufficient {
                                HStack {
                                    Text("L5R (Flat)")
                                    Spacer()
                                    Text(String(format: "%.1f%% (n=%d)", rep.flatL5RRate * 100, rep.flatCount))
                                        .monospacedDigit()
                                }
                                HStack {
                                    Text("L5R (In-Trade)")
                                    Spacer()
                                    Text(String(format: "%.1f%% (n=%d)", rep.inTradeL5RRate * 100, rep.inTradeCount))
                                        .monospacedDigit()
                                }
                            }
                        } else {
                            Text("Collecting sample (0/50)")
                                .font(.system(size: 12.5))
                                .foregroundStyle(ArcticGlassTheme.textMuted)
                        }
                    }

                    Section("Verified Expiry Slots (Runtime)") {
                        ForEach(ExpiryHorizon.allCases, id: \.self) { slot in
                            let isVerified = appState.protocolConfig.verifiedExpirySlots.contains(slot)
                            Toggle("\(slot.shortLabel) (\(slot.rawValue)s)", isOn: Binding(
                                get: { isVerified },
                                set: { enabled in
                                    var cfg = appState.protocolConfig
                                    if enabled { cfg.verifiedExpirySlots.insert(slot) }
                                    else { cfg.verifiedExpirySlots.remove(slot) }
                                    applyProtocolConfig(cfg)
                                }
                            ))
                        }
                    }

                    Section("Mirror Hosts & Schema Indices") {
                        HStack {
                            TextField("Add mirror host (e.g. market-qx.pro)", text: $newMirrorHost)
                                .autocorrectionDisabled()
                            Button("Switch") {
                                let trimmed = newMirrorHost.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty else { return }
                                var cfg = appState.protocolConfig
                                if !cfg.mirrorHosts.contains(trimmed) { cfg.mirrorHosts.append(trimmed) }
                                cfg.activeMirrorIndex = cfg.mirrorHosts.firstIndex(of: trimmed) ?? 0
                                applyProtocolConfig(cfg)
                                appState.bridgeController.switchMirrorHost(trimmed)
                                newMirrorHost = ""
                            }
                            .foregroundStyle(ArcticGlassTheme.iceCyan)
                        }

                        Stepper("colSymbol: \(appState.protocolConfig.colSymbol)", value: Binding(
                            get: { appState.protocolConfig.colSymbol },
                            set: { v in var c = appState.protocolConfig; c.colSymbol = v; applyProtocolConfig(c) }
                        ), in: 0...30)
                        Stepper("colDisplayName: \(appState.protocolConfig.colDisplayName)", value: Binding(
                            get: { appState.protocolConfig.colDisplayName },
                            set: { v in var c = appState.protocolConfig; c.colDisplayName = v; applyProtocolConfig(c) }
                        ), in: 0...30)
                        Stepper("colStandardPayout: \(appState.protocolConfig.colStandardPayout)", value: Binding(
                            get: { appState.protocolConfig.colStandardPayout },
                            set: { v in var c = appState.protocolConfig; c.colStandardPayout = v; applyProtocolConfig(c) }
                        ), in: 0...30)
                        Stepper("colIsOpen: \(appState.protocolConfig.colIsOpen)", value: Binding(
                            get: { appState.protocolConfig.colIsOpen },
                            set: { v in var c = appState.protocolConfig; c.colIsOpen = v; applyProtocolConfig(c) }
                        ), in: 0...30)
                        Stepper("colTurboPayout: \(appState.protocolConfig.colTurboPayout)", value: Binding(
                            get: { appState.protocolConfig.colTurboPayout },
                            set: { v in var c = appState.protocolConfig; c.colTurboPayout = v; applyProtocolConfig(c) }
                        ), in: 0...30)
                    }

                    Section("Day-1 iPhone Protocol Spike Checklist (a–g)") {
                        ForEach(checklist) { item in
                            Toggle(item.title, isOn: Binding(
                                get: { item.verified },
                                set: { val in
                                    Task {
                                        await appState.configStore.updateSpikeItem(id: item.id, verified: val, notes: item.notes)
                                        checklist = await appState.configStore.getSpikeChecklist()
                                    }
                                }
                            ))
                            .font(.system(size: 12.5))
                        }
                    }

                    Section("Raw WebSocket Frame Ring (\(rawFrames.count))") {
                        ForEach(rawFrames.reversed().prefix(40)) { frame in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(frame.direction)
                                        .font(.system(size: 10, weight: .heavy))
                                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                                    Text(frame.eventName)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                                    Spacer()
                                }
                                Text(frame.preview)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(ArcticGlassTheme.textSecondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Protocol Inspector")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Refresh") { Task { await loadInspectorData() } }
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                }
            }
            .task {
                await loadInspectorData()
            }
        }
    }

    private func loadInspectorData() async {
        rawFrames = await appState.configStore.recentRawFrames()
        checklist = await appState.configStore.getSpikeChecklist()
        l5rForensics = await appState.orchestrator.toxicRadar.l5rForensicsReport(for: appState.activeChartSymbol)
    }

    private func applyProtocolConfig(_ cfg: ProtocolConfig) {
        appState.protocolConfig = cfg
        Task {
            await appState.configStore.replaceConfig(cfg)
            await appState.frameParser.updateConfig(cfg)
        }
    }
}
