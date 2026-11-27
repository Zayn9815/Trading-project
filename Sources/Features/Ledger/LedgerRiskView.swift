import SwiftUI

/// Ledger & Risk Guard Screen:
/// - Isolated Real/Demo account switcher & KPI strip
/// - SessionRiskGuard 5-state pill + live Triple-Anchor lockout countdown + Quarter-Kelly stake cap
/// - v1.4 Ghost Mirror "Discipline Tax" KPI card (System-Followed vs. Off-Signal FOMO WR/PnL + net Discipline Tax)
/// - Account-agnostic Shadow Signal Audit Table (Promotion stage, Holm M, coolingDown quarantine & recovery progress).
public struct LedgerRiskView: View {
    @EnvironmentObject private var appState: KryosAppState
    @EnvironmentObject private var thermalMonitor: ThermalBudgetMonitor

    public let openSettings: () -> Void

    public init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
    }

    public var body: some View {
        ZStack {
            ArcticGlassTheme.atmosphereBackground(flatThermal: thermalMonitor.policy.disableBlurGlass)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerBar
                    riskGuardCard
                    disciplineTaxCard
                    shadowAuditSection
                }
                .padding(16)
            }
        }
        .task {
            await appState.refreshAuditSummaries()
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("LEDGER & RISK GUARD")
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(1.0)
                    .foregroundStyle(ArcticGlassTheme.iceCyan)
                Text(appState.isDemoMode ? "Isolated Demo Pool (ledger_demo.sqlite)" : "Isolated Real Pool (ledger_real.sqlite)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            Spacer()

            Picker("Account", selection: Binding(
                get: { appState.isDemoMode },
                set: { appState.switchAccountMode(toDemo: $0) }
            )) {
                Text("Demo").tag(true)
                Text("Real").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 120)

            Button(action: openSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            .padding(.leading, 6)
        }
    }

    private var riskGuardCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("SESSION RISK GUARD")
                    .font(.system(size: 11.5, weight: .heavy))
                    .foregroundStyle(ArcticGlassTheme.iceCyan)
                Spacer()
                riskStatePill
            }

            switch appState.riskState {
            case .active(let frac):
                Text("Quarter-Kelly Cap: \(String(format: "%.2f%%", frac * 100)) (max 2.00%)  |  EV Floor: +2.0%")
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            case .cautionHalfSize(let frac, let minEV):
                Text("Half-Size Caution: \(String(format: "%.2f%%", frac * 100))  |  Elevated EV Floor: \(String(format: "+%.1f%%", minEV * 100))")
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.armingAmber)
            case .cooldownLocked(let anchor), .dailyStopLocked(let anchor), .dailyProfitLocked(let anchor):
                let remMin = Int(ceil(LockoutAnchorEvaluator.remainingSeconds(anchor, nowServerEpoch: nil) / 60.0))
                Text("Triple-Anchor Lockout (\(anchor.reason.rawValue)) — ~\(remMin)m remaining")
                    .font(.system(size: 12.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.putCrimson)
            }
        }
        .padding(14)
        .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass, isDemoDashedBorder: appState.isDemoMode)
    }

    private var riskStatePill: some View {
        let (title, color): (String, Color) = {
            switch appState.riskState {
            case .active: return ("ACTIVE", ArcticGlassTheme.callMint)
            case .cautionHalfSize: return ("CAUTION 0.5x", ArcticGlassTheme.armingAmber)
            case .cooldownLocked: return ("COOLDOWN LOCKED", ArcticGlassTheme.putCrimson)
            case .dailyStopLocked: return ("DAILY STOP", ArcticGlassTheme.putCrimson)
            case .dailyProfitLocked: return ("PROFIT LOCKED", ArcticGlassTheme.callMint)
            }
        }()
        return Text(title)
            .font(.system(size: 10.5, weight: .heavy))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(ArcticGlassTheme.canvasTop)
            .background(Capsule().fill(color))
    }

    /// v1.4 Ghost Mirror "Discipline Tax" KPI Card
    private var disciplineTaxCard: some View {
        let rep = appState.disciplineReport
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("GHOST MIRROR — DISCIPLINE TAX")
                    .font(.system(size: 11.5, weight: .heavy))
                    .foregroundStyle(ArcticGlassTheme.iceCyan)
                Spacer()
                Text("Tax: $\(String(format: "%.2f", rep.netDisciplineTaxDollars))")
                    .font(.system(size: 12.5, weight: .heavy))
                    .monospacedDigit()
                    .foregroundStyle(rep.netDisciplineTaxDollars > 0 ? ArcticGlassTheme.putCrimson : ArcticGlassTheme.callMint)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("System-Followed")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textMuted)
                    Text("\(String(format: "%.1f%%", rep.followedWinRate * 100)) WR  (\(rep.systemFollowedCount))")
                        .font(.system(size: 13.5, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.callMint)
                    Text(String(format: "%+.2f USD", rep.systemFollowedPnL))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Off-Signal FOMO")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textMuted)
                    Text("\(String(format: "%.1f%%", rep.offSignalWinRate * 100)) WR  (\(rep.offSignalFOMOCount))")
                        .font(.system(size: 13.5, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.putCrimson)
                    Text(String(format: "%+.2f USD", rep.offSignalFOMOPnL))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(ArcticGlassTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("Hesitation Misses (Unplaced Winning Signals): \(rep.hesitationMissCount)")
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(ArcticGlassTheme.textMuted)
        }
        .padding(14)
        .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
    }

    private var shadowAuditSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SHADOW SIGNAL AUDIT (ACCOUNT-AGNOSTIC)")
                .font(.system(size: 12, weight: .heavy))
                .tracking(0.8)
                .foregroundStyle(ArcticGlassTheme.textSecondary)

            if appState.pooledStats.isEmpty {
                Text("No graded shadow signals recorded yet. Signals accumulate automatically across Demo and Real sessions.")
                    .font(.system(size: 13))
                    .foregroundStyle(ArcticGlassTheme.textMuted)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .arcticGlassCard(thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
            } else {
                ForEach(appState.pooledStats, id: \.pooledKey) { st in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(st.pooledKey.strategyID.displayTitle) (\(st.pooledKey.expiryHorizon.shortLabel))")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                            Spacer()
                            Text(st.promotionStatus.rawValue)
                                .font(.system(size: 10, weight: .heavy))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .foregroundStyle(ArcticGlassTheme.canvasTop)
                                .background(Capsule().fill(st.promotionStatus == .realEligible ? ArcticGlassTheme.callMint : ArcticGlassTheme.armingAmber))
                        }

                        let wr = st.totalNonTie > 0 ? Double(st.wins) / Double(st.totalNonTie) : 0
                        Text("N=\(st.totalNonTie)  |  WR \(String(format: "%.1f%%", wr * 100))  |  Holm M=\(st.totalBucketsTestedM) (\(st.holmAdjustedSignificant ? "SIG" : "NS"))")
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(ArcticGlassTheme.textSecondary)

                        if st.isCoolingDownQuarantine {
                            HStack {
                                Text("QUARANTINED — Recovery \(st.shadowRecoveryCount)/15")
                                    .font(.system(size: 11, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(ArcticGlassTheme.putCrimson)
                                Spacer()
                                ProgressView(value: Double(min(st.shadowRecoveryCount, 15)), total: 15.0)
                                    .tint(ArcticGlassTheme.armingAmber)
                                    .frame(width: 90)
                            }
                        }

                        if let repaint = st.repaintRate {
                            Text("Intrabar Repaint Rate: \(String(format: "%.1f%%", repaint * 100))")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(ArcticGlassTheme.armingAmber)
                        }
                    }
                    .padding(12)
                    .arcticGlassCard(cornerRadius: 14, thermalDisableGlass: thermalMonitor.policy.disableBlurGlass)
                }
            }
        }
    }
}
