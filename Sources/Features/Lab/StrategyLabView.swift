import SwiftUI

/// Strategy Lab:
/// - Pooled Purged/Embargoed Walk-Forward runner (Strategy x MarketKind x ExpiryHorizon x EntryMode)
/// - Persistent amber-ice "Gates skipped in replay" banner + conditional Synthetic Payout banner
/// - Tap-Lag x Payout Stress Matrix highlighting trader's real measured median tap lag from `ExecutionLagProfiler`
/// - Politis-Romano Stationary Block Bootstrap risk card + Promotion Gate verdict + 24x7 UTC Sapphire Heatmap.
public struct StrategyLabView: View {
    @EnvironmentObject private var appState: KryosAppState
    @EnvironmentObject private var thermalMonitor: ThermalBudgetMonitor

    public let openSettings: () -> Void

    @State private var strategyID: StrategyID = .otcExhaustion1m5m
    @State private var marketKind: MarketKind = .otc
    @State private var expiryHorizon: ExpiryHorizon = .s300
    @State private var entryMode: EntryMode = .nextCandle
    @State private var signalTimeframe: Timeframe = .m1
    @State private var outcome: WalkForwardOutcome?
    @State private var isRunning = false
    @State private var measuredLagSec: Double?
    @State private var heatmapMetric: HeatmapMetric = .otcToxicityL5R
    @State private var heatmapCells: [HourlyEdgeCell] = []

    public init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
    }

    public var body: some View {
        ZStack {
            ArcticGlassTheme.atmosphereBackground(flatThermal: thermalMonitor.policy.disableBlurGlass)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerBar

                    // Persistent amber-ice info banner
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(ArcticGlassTheme.armingAmber)
                        Text("Gates skipped in replay: ForexFactory news blackout, Deriv/OANDA anomaly veto, OTC crowd sentiment")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ArcticGlassTheme.armingAmber.opacity(0.14))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ArcticGlassTheme.armingAmber.opacity(0.45), lineWidth: 1))
                    )

                    configCard
                    resultSection
                    HourlyEdgeHeatmapView(cells: heatmapCells, metric: $heatmapMetric, flatThermal: thermalMonitor.policy.disableBlurGlass)
                }
                .padding(16)
            }
        }
        .task {
            measuredLagSec = await appState.lagProfiler.medianPersonalTapLagSeconds()
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("STRATEGY LAB")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(1.0)
                    .foregroundStyle(ArcticGlassTheme.iceCyan)
                Text("Purged Walk-Forward & Stationary Block Bootstrap")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
        }
    }

    private var configCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Strategy", selection: $strategyID) {
                ForEach(StrategyID.allCases, id: \.self) { s in
                    Text(s.displayTitle).tag(s)
                }
            }
            .pickerStyle(.menu)
            .tint(ArcticGlassTheme.iceCyan)

            HStack(spacing: 10) {
                Picker("Market", selection: $marketKind) {
                    Text("Live").tag(MarketKind.live)
                    Text("OTC").tag(MarketKind.otc)
                }
                .pickerStyle(.segmented)

                Picker("Entry", selection: $entryMode) {
                    Text("NEXT").tag(EntryMode.nextCandle)
                    Text("CUR").tag(EntryMode.currentCandle)
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: 10) {
                Picker("TF", selection: $signalTimeframe) {
                    ForEach(Timeframe.allCases, id: \.self) { tf in
                        Text(tf.shortLabel).tag(tf)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Expiry", selection: $expiryHorizon) {
                    ForEach(ExpiryHorizon.allCases, id: \.self) { ex in
                        Text(ex.shortLabel).tag(ex)
                    }
                }
                .pickerStyle(.menu)
                .tint(ArcticGlassTheme.iceCyan)
            }

            Button {
                runWalkForward()
            } label: {
                HStack {
                    Spacer()
                    Text(isRunning ? "Running Snapshot Replay..." : "Run Pooled Walk-Forward")
                        .font(.system(size: 14, weight: .bold))
                    Spacer()
                }
                .padding(.vertical, 12)
                .foregroundStyle(ArcticGlassTheme.canvasTop)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(ArcticGlassTheme.callGradient))
            }
            .disabled(isRunning || thermalMonitor.policy.pauseStrategyLab)
        }
        .padding(14)
        .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
    }

    @ViewBuilder
    private var resultSection: some View {
        switch outcome {
        case .insufficientData(let reason, let count):
            VStack(alignment: .leading, spacing: 6) {
                Text("INSUFFICIENT DATA (N = \(count))")
                    .font(.system(size: 13, weight: .heavy))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.armingAmber)
                Text(reason)
                    .font(.system(size: 13))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)

        case .completed(let report):
            VStack(alignment: .leading, spacing: 12) {
                if report.usedSyntheticPayouts {
                    Text("Simulated Payout Assumption — Pending Live Payout Capture")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(ArcticGlassTheme.armingAmber)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(ArcticGlassTheme.armingAmber.opacity(0.14)))
                }

                // Promotion Verdict & Core KPIs
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("OOS WR \(String(format: "%.1f%%", report.oosWinRate * 100))  (N=\(report.oosTradeCount))")
                            .font(.system(size: 16, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("Wilson 95% Low: \(String(format: "%.1f%%", report.wilsonLower95 * 100))  |  Eff Expiry: \(report.effectiveExpiryHorizon.shortLabel)")
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }
                    Spacer()
                    Text(report.passesDemoPromotionGate ? "PASSES DEMO GATE" : "SHADOW ONLY")
                        .font(.system(size: 10.5, weight: .heavy))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .foregroundStyle(ArcticGlassTheme.canvasTop)
                        .background(Capsule().fill(report.passesDemoPromotionGate ? ArcticGlassTheme.callMint : ArcticGlassTheme.putCrimson))
                }
                .padding(14)
                .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)

                // Tap-Lag Stress Matrix (highlights personal measured lag column)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("TAP-LAG STRESS MATRIX")
                            .font(.system(size: 11.5, weight: .heavy))
                            .foregroundStyle(ArcticGlassTheme.iceCyan)
                        Spacer()
                        if let lag = measuredLagSec {
                            Text("Your Median Lag: \(String(format: "%.2fs", lag))")
                                .font(.system(size: 11, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.callMint)
                        }
                    }

                    HStack(spacing: 8) {
                        ForEach([0.0, 0.5, 1.0, 2.0], id: \.self) { lag in
                            let ev = report.evByTapLag[lag] ?? 0
                            let isPersonalClosest = measuredLagSec.map { abs($0 - lag) <= 0.35 } ?? (lag == 1.0)
                            VStack(spacing: 4) {
                                Text("\(String(format: "%.1fs", lag))")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(isPersonalClosest ? ArcticGlassTheme.callMint : ArcticGlassTheme.textSecondary)
                                Text(String(format: "%+.1f%%", ev * 100))
                                    .font(.system(size: 13, weight: .heavy))
                                    .monospacedDigit()
                                    .foregroundStyle(ev >= 0 ? ArcticGlassTheme.callMint : ArcticGlassTheme.putCrimson)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isPersonalClosest ? ArcticGlassTheme.callMint.opacity(0.14) : ArcticGlassTheme.gaugeTrack.opacity(0.5))
                                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isPersonalClosest ? ArcticGlassTheme.callMint : .clear, lineWidth: 1))
                            )
                        }
                    }
                }
                .padding(14)
                .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)

                // Stationary Block Bootstrap Risk Card
                VStack(alignment: .leading, spacing: 6) {
                    Text("STATIONARY BLOCK BOOTSTRAP (250 TRADES)")
                        .font(.system(size: 11.5, weight: .heavy))
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                    HStack {
                        metricCol("P50 MDD", String(format: "%.1f%%", report.bootstrapP50MDD * 100))
                        metricCol("P95 MDD", String(format: "%.1f%%", report.bootstrapP95MDD * 100))
                        metricCol("P99 MDD", String(format: "%.1f%%", report.bootstrapP99MDD * 100))
                        metricCol("P99 Streak", "\(report.bootstrapP99LossStreak)")
                        metricCol("P(DD>=20%)", String(format: "%.1f%%", report.probabilityDD20Pct * 100))
                    }
                }
                .padding(14)
                .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
            }

        case nil:
            EmptyView()
        }
    }

    private func metricCol(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.textMuted)
            Text(value)
                .font(.system(size: 13, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(ArcticGlassTheme.textPrimary)
        }
        .frame(maxWidth: .infinity)
    }

    private func runWalkForward() {
        isRunning = true
        let symbols = appState.selectedPairs.filter { $0.marketKind == marketKind }.map(\.symbol)
        let cfg = WalkForwardConfig(
            pooledKey: PooledStrategyKey(strategyID: strategyID, marketKind: marketKind, expiryHorizon: expiryHorizon, entryMode: entryMode),
            symbols: symbols.isEmpty ? [appState.activeChartSymbol] : symbols,
            signalTimeframe: signalTimeframe,
            bootstrapPaths: thermalMonitor.policy.bootstrapPathsCap
        )
        let verified = appState.protocolConfig.verifiedExpirySlots
        let thermal = thermalMonitor.policy.state
        Task.detached(priority: .userInitiated) {
            let res = try? await appState.walkForwardEngine.run(config: cfg, verifiedExpirySlots: verified, thermalTier: thermal)
            await MainActor.run {
                self.outcome = res
                self.isRunning = false
            }
        }
    }
}
