import SwiftUI
import LightweightCharts

/// Lazy on-demand `LightweightChartsIOS` modal sheet.
/// Mounted ONLY when the user explicitly opens a pair chart (never mounted simultaneously with visible Split-Deck).
public struct ChartModalView: View {
    @EnvironmentObject private var appState: KryosAppState
    @Environment(\.dismiss) private var dismiss

    public let pair: SelectedPairConfig
    @State private var selectedTimeframe: Timeframe = .m5
    @State private var candles: [ClosedCandle] = []

    public init(pair: SelectedPairConfig) {
        self.pair = pair
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                ArcticGlassTheme.canvasTop.ignoresSafeArea()

                VStack(spacing: 12) {
                    Picker("Timeframe", selection: $selectedTimeframe) {
                        ForEach(Timeframe.allCases, id: \.self) { tf in
                            Text(tf.shortLabel).tag(tf)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    LightweightChartRepresentable(candles: candles, showSMCMarkers: pair.marketKind == .live && (selectedTimeframe == .m30 || selectedTimeframe == .h1))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding(.horizontal)
                        .padding(.bottom)
                }
            }
            .navigationTitle("\(pair.displayName) (\(pair.marketKind.rawValue.uppercased()))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(ArcticGlassTheme.iceCyan)
                }
            }
        }
        .task(id: selectedTimeframe) {
            candles = (try? await appState.marketStore.fetchCandles(symbol: pair.symbol, timeframe: selectedTimeframe, limit: 220)) ?? []
        }
    }
}

private struct LightweightChartRepresentable: UIViewRepresentable {
    let candles: [ClosedCandle]
    let showSMCMarkers: Bool

    final class Coordinator {
        var series: CandlestickSeries?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> LightweightCharts {
        let chart = LightweightCharts(options: KryosChartStyle.chartOptions())
        context.coordinator.series = chart.addCandlestickSeries(options: KryosChartStyle.candlestickOptions())
        return chart
    }

    func updateUIView(_ uiView: LightweightCharts, context: Context) {
        guard let series = context.coordinator.series else { return }
        let data = candles.map { bar in
            CandlestickData(
                time: .utc(timestamp: bar.openTime),
                open: bar.open,
                high: bar.high,
                low: bar.low,
                close: bar.close
            )
        }
        series.setData(data: data)

        if showSMCMarkers, candles.count >= 10 {
            let last = candles[candles.count - 1]
            series.setMarkers(data: [KryosChartStyle.smcMarker(at: last.openTime)])
        } else {
            series.setMarkers(data: [])
        }
    }
}
