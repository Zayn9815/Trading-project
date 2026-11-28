import SwiftUI

public struct ManualScanResultSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var thermalMonitor: ThermalBudgetMonitor

    public let result: ManualScanResult
    public let runState: ManualScanRunState
    public let onRescan: @MainActor () -> Void

    public init(result: ManualScanResult, runState: ManualScanRunState, onRescan: @escaping @MainActor () -> Void) {
        self.result = result
        self.runState = runState
        self.onRescan = onRescan
    }

    private var flatThermal: Bool { thermalMonitor.policy.disableBlurGlass }

    private var verdictColor: Color {
        switch result.verdict {
        case .call: return ArcticGlassTheme.callMint
        case .put: return ArcticGlassTheme.putCrimson
        case .noTrade: return ArcticGlassTheme.armingAmber
        }
    }

    private var verdictIcon: String {
        switch result.verdict {
        case .call: return "arrow.up.right.circle.fill"
        case .put: return "arrow.down.right.circle.fill"
        case .noTrade: return "hand.raised.fill"
        }
    }

    public var body: some View {
        ZStack {
            ArcticGlassTheme.atmosphereBackground(flatThermal: flatThermal)
            VStack(spacing: 0) {
                sheetHeader
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 10)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        verdictHeroCard
                        candleLockBar
                        strategyConsensusCard
                        mathTelemetryCard
                        psychologyTelemetryCard
                        domTelemetryCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
                footerActionBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(flatThermal ? AnyShapeStyle(ArcticGlassTheme.flatThermalCanvas) : AnyShapeStyle(ArcticGlassTheme.canvasTop.opacity(0.92)))
            }
        }
        .preferredColorScheme(.dark)
    }

    private var sheetHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(result.displayName)
                        .font(.system(size: 17, weight: .heavy))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                    Text(result.marketKind.rawValue.uppercased())
                        .font(.system(size: 9.5, weight: .heavy))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(ArcticGlassTheme.badgeViolet.opacity(0.3)))
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                    Text(result.timeframe.shortLabel.uppercased())
                        .font(.system(size: 9.5, weight: .heavy))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(ArcticGlassTheme.activeChipCyan.opacity(0.18)))
                        .foregroundStyle(ArcticGlassTheme.activeChipCyan)
                }
                Text("Manual Scan  •  \(formattedTimestamp(result.timestamp))")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(ArcticGlassTheme.textSecondary)
            }
            .buttonStyle(.plain)
        }
    }

    private var verdictHeroCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                ScoreRingGaugeView(score: result.convictionScore, size: 62, mode: .quality)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: verdictIcon)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(verdictColor)
                        Text(result.verdict.headlineLabel)
                            .font(.system(size: 22, weight: .heavy))
                            .tracking(1.0)
                            .foregroundStyle(verdictColor)
                    }
                    HStack(spacing: 10) {
                        metricInlineBadge(label: "EV", value: String(format: "%+.1f%%", result.calibratedEV * 100), valueColor: result.calibratedEV >= 0 ? ArcticGlassTheme.callMint : ArcticGlassTheme.putCrimson)
                        metricInlineBadge(label: "EXPIRY", value: result.recommendedExpiry.shortLabel.uppercased(), valueColor: ArcticGlassTheme.textPrimary)
                    }
                }
                Spacer()
            }
            if case .noTrade(let reasons) = result.verdict, !reasons.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("HOLD / NO-TRADE GATES")
                        .font(.system(size: 10, weight: .heavy))
                        .tracking(0.8)
                        .foregroundStyle(ArcticGlassTheme.armingAmber)
                    ForEach(reasons, id: \.self) { reason in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(ArcticGlassTheme.armingAmber)
                                .padding(.top, 2)
                            Text(reason)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ArcticGlassTheme.textPrimary)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(ArcticGlassTheme.armingAmber.opacity(0.12))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ArcticGlassTheme.armingAmber.opacity(0.35), lineWidth: 1))
                )
            }
        }
        .padding(14)
        .arcticGlassCard(cornerRadius: 16, thermalDisableGlass: flatThermal)
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(verdictColor.opacity(0.45), lineWidth: 1.2))
    }

    private var candleLockBar: some View {
        let lockColor = result.isCandleLocked ? ArcticGlassTheme.iceCyan : ArcticGlassTheme.armingAmber
        return HStack(spacing: 8) {
            Image(systemName: result.isCandleLocked ? "lock.shield.fill" : "lock.open.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(lockColor)
            Text(result.isCandleLocked ? "ANTI-FLIP CANDLE LOCKED" : "CANDLE UNLOCKED (INTRABAR)")
                .font(.system(size: 11, weight: .heavy))
                .tracking(0.6)
                .foregroundStyle(lockColor)
            Spacer()
            Text("Closes in \(result.secondsToCandleClose)s")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(ArcticGlassTheme.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(lockColor.opacity(0.16)))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .arcticGlassCard(cornerRadius: 12, thermalDisableGlass: flatThermal)
    }

    private var strategyConsensusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("STRATEGY CONSENSUS", icon: "checkmark.seal.fill", accent: ArcticGlassTheme.iceCyan)
            if result.agreeingStrategies.isEmpty && result.conflictingStrategies.isEmpty {
                Text("No strategies triggered for this candle.")
                    .font(.system(size: 12))
                    .foregroundStyle(ArcticGlassTheme.textMuted)
            } else {
                if !result.agreeingStrategies.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("AGREEING (\(result.agreeingStrategies.count))")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(ArcticGlassTheme.callMint)
                        ManualScanTagFlowLayout(spacing: 6) {
                            ForEach(result.agreeingStrategies, id: \.self) { name in
                                strategyPill(name, icon: "checkmark.circle.fill", color: ArcticGlassTheme.callMint)
                            }
                        }
                    }
                }
                if !result.conflictingStrategies.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("CONFLICTING (\(result.conflictingStrategies.count))")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(ArcticGlassTheme.putCrimson)
                        ManualScanTagFlowLayout(spacing: 6) {
                            ForEach(result.conflictingStrategies, id: \.self) { name in
                                strategyPill(name, icon: "xmark.circle.fill", color: ArcticGlassTheme.putCrimson)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .arcticGlassCard(cornerRadius: 16, thermalDisableGlass: flatThermal)
    }

    private var mathTelemetryCard: some View {
        let m = result.mathSummary
        let halfLifeText = m.ouHalfLifeBars.map { String(format: "%.1f bars", $0) } ?? "N/A"
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle("QUANT MATH TELEMETRY", icon: "function", accent: ArcticGlassTheme.activeChipCyan)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                telemetryCell("Entropy", String(format: "%.3f", m.entropy))
                telemetryCell("Hurst Exp", String(format: "%.3f", m.hurst))
                telemetryCell("Kalman Vel", String(format: "%+.5f", m.kalmanVelocity))
                telemetryCell("Kalman Accel", String(format: "%+.5f", m.kalmanAcceleration))
                telemetryCell("OU Half-Life", halfLifeText)
                telemetryCell("GARCH Vol Ratio", String(format: "%.2fx", m.garchVolRatio))
            }
        }
        .padding(14)
        .arcticGlassCard(cornerRadius: 16, thermalDisableGlass: flatThermal)
    }

    private var psychologyTelemetryCard: some View {
        let p = result.psychologySummary
        let trapColor: Color = p.herdTrapPct >= 65 ? ArcticGlassTheme.putCrimson : (p.herdTrapPct >= 40 ? ArcticGlassTheme.armingAmber : ArcticGlassTheme.callMint)
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle("PSYCHOLOGY & CROWD TRAP", icon: "brain.head.profile", accent: ArcticGlassTheme.badgeViolet)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                telemetryCell("Psychology Score", "\(Int(round(p.psychologyScore))) / 100")
                telemetryCell("Herd Trap Risk", String(format: "%.0f%%", p.herdTrapPct), valueColor: trapColor)
                telemetryCell("Round Number", p.roundNumberStatus)
                telemetryCell("Session", p.sessionTag)
            }
        }
        .padding(14)
        .arcticGlassCard(cornerRadius: 16, thermalDisableGlass: flatThermal)
    }

    private var domTelemetryCard: some View {
        let d = result.domSummary
        let healthColor: Color = d.selectorHealthPct >= 80 ? ArcticGlassTheme.callMint : (d.selectorHealthPct >= 50 ? ArcticGlassTheme.armingAmber : ArcticGlassTheme.putCrimson)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("WEB DOM TELEMETRY", icon: "doc.text.magnifyingglass", accent: ArcticGlassTheme.callMint)
                Spacer()
                Text("HEALTH \(Int(round(d.selectorHealthPct)))%")
                    .font(.system(size: 10, weight: .heavy))
                    .monospacedDigit()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .foregroundStyle(ArcticGlassTheme.canvasTop)
                    .background(Capsule().fill(healthColor))
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                telemetryCell("DOM Price", d.domPrice.map { String(format: "%.5f", $0) } ?? "N/A")
                telemetryCell("WS Price Delta", d.wsPriceDelta.map { String(format: "%+.5f", $0) } ?? "N/A")
                telemetryCell("DOM Payout", d.domPayoutPct.map { "\(Int(round($0)))%" } ?? "N/A", valueColor: ArcticGlassTheme.callMint)
                telemetryCell("DOM Timer", d.domTimerSeconds.map { "\($0)s" } ?? "N/A")
                telemetryCell("Traders Mood", d.sentimentPct.map { String(format: "%.0f%% CALL", $0) } ?? "N/A")
                telemetryCell("Account Mode", d.accountMode.uppercased(), valueColor: d.accountMode.uppercased() == "REAL" ? ArcticGlassTheme.callMint : ArcticGlassTheme.armingAmber)
            }
            if let sentiment = d.sentimentPct { staticSentimentBar(callPct: sentiment) }
        }
        .padding(14)
        .arcticGlassCard(cornerRadius: 16, thermalDisableGlass: flatThermal)
    }

    private var footerActionBar: some View {
        Button { onRescan() } label: {
            HStack(spacing: 8) {
                if runState.isScanning {
                    ProgressView().tint(ArcticGlassTheme.canvasTop).scaleEffect(0.85)
                    Text("SCANNING DOM & ENGINE...").font(.system(size: 13.5, weight: .heavy))
                } else if runState.cooldownSeconds > 0 {
                    Image(systemName: "clock.fill").font(.system(size: 13, weight: .bold))
                    Text("RESCAN COOLDOWN (\(runState.cooldownSeconds)s)").font(.system(size: 13.5, weight: .heavy)).monospacedDigit()
                } else {
                    Image(systemName: "scope").font(.system(size: 14, weight: .bold))
                    Text("RESCAN NOW").font(.system(size: 14, weight: .heavy)).tracking(0.8)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .foregroundStyle(runState.canTriggerScan ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textSecondary)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(runState.canTriggerScan ? AnyShapeStyle(ArcticGlassTheme.callGradient) : AnyShapeStyle(ArcticGlassTheme.gaugeTrack)))
        }
        .buttonStyle(.plain)
        .disabled(!runState.canTriggerScan)
    }

    private func sectionTitle(_ title: String, icon: String, accent: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .bold)).foregroundStyle(accent)
            Text(title).font(.system(size: 11, weight: .heavy)).tracking(0.8).foregroundStyle(ArcticGlassTheme.textSecondary)
        }
    }

    private func metricInlineBadge(label: String, value: String, valueColor: Color) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.system(size: 10, weight: .bold)).foregroundStyle(ArcticGlassTheme.textMuted)
            Text(value).font(.system(size: 12, weight: .heavy)).monospacedDigit().foregroundStyle(valueColor)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(ArcticGlassTheme.gaugeTrack.opacity(0.65)))
    }

    private func strategyPill(_ name: String, icon: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10.5, weight: .bold))
            Text(name).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.14)).overlay(Capsule().strokeBorder(color.opacity(0.4), lineWidth: 1)))
    }

    private func telemetryCell(_ label: String, _ value: String, valueColor: Color = ArcticGlassTheme.textPrimary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(ArcticGlassTheme.textSecondary).lineLimit(1)
            Text(value).font(.system(size: 13, weight: .bold)).monospacedDigit().foregroundStyle(valueColor).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(ArcticGlassTheme.gaugeTrack.opacity(flatThermal ? 0.85 : 0.45)))
    }

    private func staticSentimentBar(callPct: Double) -> some View {
        let clamped = min(max(callPct, 0), 100)
        return VStack(spacing: 4) {
            HStack {
                Text("CALL \(Int(round(clamped)))%").font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.callMint)
                Spacer()
                Text("PUT \(Int(round(100 - clamped)))%").font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(ArcticGlassTheme.putCrimson)
            }
            GeometryReader { geo in
                HStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(ArcticGlassTheme.callMint).frame(width: max(4, geo.size.width * (clamped / 100.0) - 1))
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(ArcticGlassTheme.putCrimson).frame(maxWidth: .infinity)
                }
            }
            .frame(height: 6)
        }
        .padding(.top, 2)
    }

    private func formattedTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}

private struct ManualScanTagFlowLayout: Layout {
    let spacing: CGFloat
    init(spacing: CGFloat = 6) { self.spacing = spacing }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, x), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
