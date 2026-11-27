import SwiftUI

public enum AppTab: String, CaseIterable, Identifiable {
    case deck = "Deck"
    case scanner = "Scanner"
    case lab = "Lab"
    case ledger = "Ledger"

    public var id: String { rawValue }

    public var iconName: String {
        switch self {
        case .deck: return "rectangle.split.1x2.fill"
        case .scanner: return "waveform.path.ecg"
        case .lab: return "flask.fill"
        case .ledger: return "shield.lefthalf.filled"
        }
    }
}

/// Root navigation shell:
/// - Blocks entry behind `FirstRunDisclosureView` until accepted in GRDB.
/// - Keeps the single `QuotexBridgeController` `WKWebView` alive in a persistent `ZStack` layer across all tabs.
/// - Renders the 4-tab frosted Arctic Glass bottom dock + Settings/Protocol Inspector sheets.
public struct AppNavigationRoot: View {
    @EnvironmentObject private var appState: KryosAppState
    @EnvironmentObject private var thermalMonitor: ThermalBudgetMonitor
    @State private var selectedTab: AppTab = .deck
    @State private var showSettings = false
    @State private var showProtocolInspector = false

    public init() {}

    public var body: some View {
        Group {
            if !appState.disclosureAccepted {
                FirstRunDisclosureView {
                    appState.acceptDisclosure()
                }
            } else {
                mainShell
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(openProtocolInspector: {
                showSettings = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    showProtocolInspector = true
                }
            })
            .environmentObject(appState)
            .environmentObject(appState.feedbackEngine)
        }
        .sheet(isPresented: $showProtocolInspector) {
            ProtocolInspectorDrawer()
                .environmentObject(appState)
        }
    }

    private var mainShell: some View {
        VStack(spacing: 0) {
            ZStack {
                // Layer 0: Persistent Split-Deck (keeps WKWebView alive across tab switches)
                SplitDeckView(
                    openSettings: { showSettings = true },
                    openProtocolInspector: { showProtocolInspector = true }
                )
                .opacity(selectedTab == .deck ? 1 : 0)
                .allowsHitTesting(selectedTab == .deck)

                if selectedTab == .scanner {
                    ScannerDashboardView(openSettings: { showSettings = true })
                } else if selectedTab == .lab {
                    StrategyLabView(openSettings: { showSettings = true })
                } else if selectedTab == .ledger {
                    LedgerRiskView(openSettings: { showSettings = true })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            frostedBottomDock
        }
        .background(ArcticGlassTheme.canvasTop.ignoresSafeArea())
    }

    private var frostedBottomDock: some View {
        HStack(spacing: 8) {
            ForEach(AppTab.allCases) { tab in
                let isSelected = (selectedTab == tab)
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.iconName)
                            .font(.system(size: 16, weight: .semibold))
                        Text(tab.rawValue)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(isSelected ? ArcticGlassTheme.textPrimary : ArcticGlassTheme.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(ArcticGlassTheme.activeChipCyan.opacity(0.18))
                                .overlay(Capsule().strokeBorder(ArcticGlassTheme.activeChipCyan.opacity(0.75), lineWidth: 1))
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .arcticGlassCard(
            cornerRadius: 20,
            thermalDisableGlass: thermalMonitor.policy.disableBlurGlass,
            isHUDPill: true
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .padding(.top, 4)
    }
}
