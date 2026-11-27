import SwiftUI

/// Settings View:
/// - 7-day SideStore / LiveContainer signing countdown bar + "Refreshed Today" button
/// - "Export Backup Now" WAL-safe backup into `Documents/Backups/`
/// - Experimental switches (all default `false`), v1.4 Earcons & Voice toggles
/// - Isolated "Reset Demo Sandbox" (touches ONLY `ledger_demo.sqlite`).
public struct SettingsView: View {
    @EnvironmentObject private var appState: KryosAppState
    @EnvironmentObject private var feedbackEngine: AlertFeedbackEngine
    @Environment(\.dismiss) private var dismiss

    public let openProtocolInspector: () -> Void

    @State private var backupStatusMessage: String?
    @State private var showResetDemoAlert = false

    public init(openProtocolInspector: @escaping () -> Void) {
        self.openProtocolInspector = openProtocolInspector
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                ArcticGlassTheme.canvasTop.ignoresSafeArea()

                Form {
                    Section("7-Day SideStore / LiveContainer Signing") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Days Remaining")
                                    .font(.system(size: 14, weight: .semibold))
                                Spacer()
                                Text(String(format: "%.1f / 7.0 days", appState.signingDaysRemaining))
                                    .font(.system(size: 14, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(appState.signingDaysRemaining < 2 ? ArcticGlassTheme.putCrimson : ArcticGlassTheme.callMint)
                            }
                            ProgressView(value: appState.signingDaysRemaining, total: 7.0)
                                .tint(appState.signingDaysRemaining < 2 ? ArcticGlassTheme.putCrimson : ArcticGlassTheme.callMint)
                            Text("Enable \"Fix Local Notifications\" in LiveContainer settings for Day 5 & Day 6 alerts.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(ArcticGlassTheme.textMuted)

                            Button("Refreshed Today") {
                                Task {
                                    await appState.signingScheduler.markRefreshedToday()
                                    appState.signingDaysRemaining = await appState.signingScheduler.daysRemaining()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(ArcticGlassTheme.iceCyan)
                        }
                    }

                    Section("Backups & Diagnostics") {
                        Button("Export Backup Now (WAL-Safe)") {
                            Task {
                                do {
                                    let url = try await appState.backupService.exportFullBackupNow()
                                    backupStatusMessage = "Saved to Documents/Backups/\(url.lastPathComponent)"
                                } catch {
                                    backupStatusMessage = "Backup error: \(error.localizedDescription)"
                                }
                            }
                        }
                        if let msg = backupStatusMessage {
                            Text(msg)
                                .font(.system(size: 12))
                                .foregroundStyle(ArcticGlassTheme.callMint)
                        }

                        Button("Open Protocol Inspector & Day-1 Spike Logger") {
                            openProtocolInspector()
                        }
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                    }

                    Section("Audio & Peripheral Cues (v1.4)") {
                        Toggle("Synthesized Sub-120ms Earcons", isOn: $feedbackEngine.earconsEnabled)
                        Toggle("Voice Signal Callouts", isOn: $feedbackEngine.voiceAlertsEnabled)
                    }

                    Section("Experimental Telemetry (Default Off)") {
                        Toggle("Experimental Market-Data Subscriptions", isOn: Binding(
                            get: { appState.protocolConfig.enableExperimentalMarketDataSubscriptions },
                            set: { val in updateConfig { $0.enableExperimentalMarketDataSubscriptions = val } }
                        ))
                        Toggle("Experimental Background Relay", isOn: Binding(
                            get: { appState.protocolConfig.enableExperimentalBackgroundRelay },
                            set: { val in updateConfig { $0.enableExperimentalBackgroundRelay = val } }
                        ))
                        Toggle("Experimental CURRENT_CANDLE (Can Repaint)", isOn: Binding(
                            get: { appState.protocolConfig.enableExperimentalCurrentCandle },
                            set: { val in updateConfig { $0.enableExperimentalCurrentCandle = val } }
                        ))
                    }

                    Section("Demo Sandbox") {
                        Button("Reset Demo Sandbox (ledger_demo.sqlite only)", role: .destructive) {
                            showResetDemoAlert = true
                        }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                }
            }
            .alert("Reset Demo Sandbox?", isPresented: $showResetDemoAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Reset Demo", role: .destructive) {
                    Task {
                        try? await appState.demoLedger.resetDemoSandbox()
                        await appState.refreshAuditSummaries()
                    }
                }
            } message: {
                Text("Clears ONLY ledger_demo.sqlite. Real ledger and shadow_signals.sqlite remain completely untouched.")
            }
        }
    }

    private func updateConfig(_ mutate: @escaping @Sendable (inout ProtocolConfig) -> Void) {
        var copy = appState.protocolConfig
        mutate(&copy)
        appState.protocolConfig = copy
        Task {
            await appState.configStore.replaceConfig(copy)
            await appState.frameParser.updateConfig(copy)
            await appState.orchestrator.updateScanConfiguration(
                scanMode: appState.scanMode,
                selectedPairs: appState.selectedPairs,
                intrabarMasterEnabled: copy.enableExperimentalCurrentCandle,
                verifiedExpirySlots: copy.verifiedExpirySlots
            )
        }
    }
}
