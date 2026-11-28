import SwiftUI
import WebKit

private struct PersistentWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

public struct SplitDeckView: View {
    @EnvironmentObject private var appState: KryosAppState
    @EnvironmentObject private var thermalMonitor: ThermalBudgetMonitor
    @EnvironmentObject private var pipCoordinator: PiPHUDCoordinator
    @EnvironmentObject private var bridgeController: QuotexBridgeController

    public let openSettings: () -> Void
    public let openProtocolInspector: () -> Void

    @State private var showDiagnosticPopover = false

    public init(openSettings: @escaping () -> Void, openProtocolInspector: @escaping () -> Void) {
        self.openSettings = openSettings
        self.openProtocolInspector = openProtocolInspector
    }

    private var peripheralBezelColor: Color {
        switch appState.hudModel.armingState {
        case .confirmed(let sig, _): return sig.direction == .call ? ArcticGlassTheme.callMint : ArcticGlassTheme.putCrimson
        case .arming: return ArcticGlassTheme.armingAmber
        case .aborted: return ArcticGlassTheme.putCrimson
        case .scanning, .disciplineTelemetryOnly: return ArcticGlassTheme.textMuted.opacity(0.45)
        }
    }

    private var headlineLabel: String {
        switch appState.hudModel.armingState {
        case .scanning: return "SCANNING"
        case .disciplineTelemetryOnly: return "DISCIPLINE"
        case .arming(_, let sec): return "ARMING T-\(sec)s"
        case .confirmed(let sig, _): return sig.direction == .call ? "CALL" : "PUT"
        case .aborted: return "ABORTED"
        }
    }

    private var stateAccentColor: Color {
        switch appState.hudModel.armingState {
        case .confirmed(let sig, _): return sig.direction == .call ? ArcticGlassTheme.callMint : ArcticGlassTheme.putCrimson
        case .arming: return ArcticGlassTheme.armingAmber
        case .aborted: return ArcticGlassTheme.putCrimson
        case .scanning, .disciplineTelemetryOnly: return ArcticGlassTheme.iceCyan
        }
    }

    public var body: some View {
        GeometryReader { _ in
            VStack(spacing: 0) {
                Rectangle().fill(peripheralBezelColor).frame(height: 2)
                hudBar.frame(height: 82).padding(.horizontal, 8).padding(.vertical, 4)

                if let warning = activeWarningBanner {
                    Button(action: openProtocolInspector) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11, weight: .bold))
                            Text(warning).font(.system(size: 11, weight: .bold)).lineLimit(1)
                            Spacer()
                            Text("Inspector").font(.system(size: 10, weight: .heavy)).underline()
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(ArcticGlassTheme.putCrimson.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                }

                if let drift = appState.hudModel.reflexDriftAdvisory {
                    HStack(spacing: 6) {
                        Image(systemName: "gauge.with.dots.needle.67percent").font(.system(size: 11))
                        Text(drift).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        Spacer()
                    }
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(ArcticGlassTheme.armingAmber.opacity(0.92))
                }

                PersistentWebViewRepresentable(webView: bridgeController.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(ArcticGlassTheme.canvasTop)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .popover(isPresented: $showDiagnosticPopover) {
            diagnosticPopoverContent.presentationCompactAdaptation(.popover)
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

    private var activeWarningBanner: String? {
        switch appState.healthState {
        case .signalsDisabled(let reason): return "SIGNALS DISABLED — \(reason)"
        case .riskGuardBlind: return "Order Telemetry Degraded — Anti-Martingale Breaker Offline"
        case .healthy: return appState.hudModel.expiryMismatchWarning ? "Expiry Mismatch (> +/-5s drift) — Align Quotex Timer" : nil
        }
    }

    private var hudBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                ScoreRingGaugeView(score: appState.latestCandidate?.setupQualityScore ?? 0, size: 40, mode: .quality)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(appState.isDemoMode ? "DEMO" : "REAL")
                            .font(.system(size: 9, weight: .heavy))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .foregroundStyle(ArcticGlassTheme.canvasTop)
                            .background(Capsule().fill(appState.isDemoMode ? ArcticGlassTheme.armingAmber : ArcticGlassTheme.callMint))
                        if appState.hudModel.activeTickSource == .derivReference {
                            Text("REF").font(.system(size: 8.5, weight: .bold)).foregroundStyle(ArcticGlassTheme.iceCyan)
                        }
                    }
                    Text(appState.hudModel.scanningSummaryLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 2)

            Button { showDiagnosticPopover = true } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 5) {
                        Text(headlineLabel)
                            .font(.system(size: 13.5, weight: .heavy))
                            .tracking(0.6)
                            .foregroundStyle(stateAccentColor)
                            .lineLimit(1)
                        if let cd = appState.hudModel.countdownSeconds {
                            Text("\(cd)s")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                        }
                    }
                    HStack(spacing: 4) {
                        if let cand = appState.latestCandidate {
                            Text(cand.bucket.expiryHorizon.shortLabel).font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.textSecondary)
                            Text("\(Int(round(cand.payoutDecimal * 100)))%").font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.callMint)
                            if cand.requiresIntrabarWarning {
                                Text("Intrabar").font(.system(size: 9, weight: .bold)).foregroundStyle(ArcticGlassTheme.armingAmber)
                            }
                        } else {
                            Text("Tap for telemetry").font(.system(size: 10, weight: .medium)).foregroundStyle(ArcticGlassTheme.textMuted)
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(stateAccentColor.opacity(0.12))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(stateAccentColor.opacity(0.45), lineWidth: 1))
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 2)

            HStack(spacing: 7) {
                hudManualScanButton

                if appState.scanMode == .watchlist,
                   let cand = appState.latestCandidate,
                   cand.bucket.symbol != appState.activeChartSymbol {
                    Button {
                        Task { _ = await bridgeController.switchDisplayedAsset(displayName: cand.displayName, marketKind: cand.bucket.marketKind) }
                    } label: {
                        Image(systemName: "arrow.right.circle.fill").font(.system(size: 18)).foregroundStyle(ArcticGlassTheme.activeChipCyan)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    if pipCoordinator.isPiPActive {
                        pipCoordinator.stopPiPWithoutDestroyingLayer()
                        appState.audioCoordinator.deactivateForForegroundSplitDeck()
                    } else {
                        appState.audioCoordinator.activateForPiP()
                        pipCoordinator.startPiPIfReady()
                    }
                } label: {
                    Image(systemName: pipCoordinator.isPiPActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(pipCoordinator.isPiPActive ? ArcticGlassTheme.callMint : ArcticGlassTheme.textSecondary)
                }
                .buttonStyle(.plain)

                Button(action: openSettings) {
                    Image(systemName: "gearshape.fill").font(.system(size: 15)).foregroundStyle(ArcticGlassTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .arcticGlassCard(
            cornerRadius: 16,
            thermalDisableGlass: thermalMonitor.policy.disableBlurGlass,
            isDemoDashedBorder: appState.isDemoMode,
            isHUDPill: true
        )
    }

    private var hudManualScanButton: some View {
        let state = appState.manualScanState
        return Button {
            appState.triggerManualScan(symbol: nil)
        } label: {
            VStack(spacing: 2) {
                if state.isScanning {
                    ProgressView().tint(ArcticGlassTheme.canvasTop).scaleEffect(0.68).frame(width: 15, height: 15)
                } else {
                    Image(systemName: "scope").font(.system(size: 14, weight: .bold)).frame(width: 15, height: 15)
                }
                Text(state.cooldownSeconds > 0 ? "\(state.cooldownSeconds)s" : "SCAN")
                    .font(.system(size: 9, weight: .heavy)).tracking(0.5).monospacedDigit()
            }
            .foregroundStyle(state.canTriggerScan ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textPrimary)
            .frame(width: 44, height: 42)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(state.canTriggerScan ? AnyShapeStyle(ArcticGlassTheme.callGradient) : AnyShapeStyle(ArcticGlassTheme.gaugeTrack))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(state.canTriggerScan ? ArcticGlassTheme.callMint.opacity(0.65) : ArcticGlassTheme.iceCyan.opacity(0.35), lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
        .disabled(!state.canTriggerScan)
        .accessibilityLabel("Manual Scan Active Pair")
    }

    private var diagnosticPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Signal Diagnostic Metadata (11 Fields)")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
            if let c = appState.latestCandidate {
                diagRow("1. Asset", c.displayName)
                diagRow("2. Mode", c.bucket.marketKind.rawValue.uppercased())
                diagRow("3. TickSource", c.tickSource.rawValue)
                diagRow("4. Direction", c.direction.rawValue.uppercased())
                diagRow("5. Effective Expiry", c.bucket.expiryHorizon.shortLabel)
                diagRow("6. EntryMode", c.entryMode.shortBadge)
                diagRow("7. Regime", c.regime.regime.rawValue)
                diagRow("8. OU Half-Life", c.ouHalfLifeBars.map { String(format: "%.1f bars", $0) } ?? "N/A")
                diagRow("9. Setup Quality", "\(Int(round(c.setupQualityScore))) / 100")
                diagRow("10. Calibrated EV", String(format: "%+.1f%%", c.expectedValue * 100))
                let wrText = c.rollingBucketWinRate.map { String(format: "%.1f%%", $0 * 100) } ?? "N/A"
                diagRow("11. Pair Live Health", "\(wrText) (N=\(c.rollingBucketSampleCount))")
            } else {
                Text("No active signal candidate yet. Scanning selected pairs with causal Layer 0–4 gates.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
        .padding(16)
        .frame(width: 290)
        .background(ArcticGlassTheme.flatThermalCard)
    }

    private func diagRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.system(size: 11.5, weight: .medium)).foregroundStyle(ArcticGlassTheme.textSecondary)
            Spacer()
            Text(value).font(.system(size: 12, weight: .bold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.textPrimary)
        }
    }
}
