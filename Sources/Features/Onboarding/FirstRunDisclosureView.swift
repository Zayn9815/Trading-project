import SwiftUI

/// Mandatory First-Run Disclosure View persisted in `market_candles.sqlite` (`app_meta`).
/// Blocks app entry until accepted, covering Quotex ToS/regional risk, experimental intrabar repainting,
/// and LiveContainer inter-guest security & notification/file-picker setup.
public struct FirstRunDisclosureView: View {
    public let onAccept: () -> Void
    @State private var checkedToS = false
    @State private var checkedIntrabar = false
    @State private var checkedLiveContainer = false

    public init(onAccept: @escaping () -> Void) {
        self.onAccept = onAccept
    }

    private var canProceed: Bool {
        checkedToS && checkedIntrabar && checkedLiveContainer
    }

    public var body: some View {
        ZStack {
            ArcticGlassTheme.atmosphereBackground(flatThermal: false)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("KRYOS SIGNAL")
                            .font(.system(size: 13, weight: .heavy))
                            .tracking(1.4)
                            .foregroundStyle(ArcticGlassTheme.iceCyan)
                        Text("Mandatory Risk & Runtime Disclosure")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(ArcticGlassTheme.textPrimary)
                        Text("Kryos Signal is strictly a passive quantitative telemetry and discipline terminal. It never clicks Call/Put, never edits stake inputs, and never sends order frames.")
                            .font(.system(size: 14))
                            .foregroundStyle(ArcticGlassTheme.textSecondary)
                    }

                    disclosureCard(
                        title: "1. Quotex ToS, Account & Regional Risk",
                        bodyText: "Unofficial WebSocket observation is not endorsed by Quotex and may violate Terms of Service or trigger session resets or account restrictions. Binary options carry a high probability of total stake loss and may be restricted in your jurisdiction. Sideloading does not remove broker enforcement or iOS sandbox limits. Always begin in Demo mode.",
                        isChecked: $checkedToS
                    )

                    disclosureCard(
                        title: "2. Experimental Intrabar Entry Mode",
                        bodyText: "CURRENT_CANDLE mode evaluates forming candles live, can repaint before candle close, is hard-blocked on 1m due to the 30-second purchase lockout, and remains shadowOnly until passing Strategy Lab and forward Demo verification gates.",
                        isChecked: $checkedIntrabar
                    )

                    disclosureCard(
                        title: "3. LiveContainer Security & Setup Checklist",
                        bodyText: "LiveContainer guest apps do not provide hardware inter-guest sandboxing. Never install untrusted third-party IPAs alongside a brokerage session. In LiveContainer settings, enable both \"Fix Local Notifications\" and \"Fix File Picker\" so 7-day signing reminders and SQLite backups work reliably.",
                        isChecked: $checkedLiveContainer
                    )

                    Button(action: onAccept) {
                        Text("Acknowledge & Enter Kryos Signal (Demo First)")
                            .font(.system(size: 16, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .foregroundStyle(canProceed ? ArcticGlassTheme.canvasTop : ArcticGlassTheme.textMuted)
                            .background {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(canProceed ? AnyShapeStyle(ArcticGlassTheme.callGradient) : AnyShapeStyle(ArcticGlassTheme.gaugeTrack))
                            }
                    }
                    .disabled(!canProceed)
                    .padding(.top, 6)
                }
                .padding(20)
            }
        }
    }

    private func disclosureCard(title: String, bodyText: String, isChecked: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.textPrimary)
            Text(bodyText)
                .font(.system(size: 13.5))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                isChecked.wrappedValue.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isChecked.wrappedValue ? "checkmark.square.fill" : "square")
                        .font(.system(size: 18))
                        .foregroundStyle(isChecked.wrappedValue ? ArcticGlassTheme.callMint : ArcticGlassTheme.textMuted)
                    Text("I understand and accept")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ArcticGlassTheme.textPrimary)
                }
                .padding(.top, 4)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .arcticGlassCard()
    }
}
