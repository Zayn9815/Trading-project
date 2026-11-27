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

    func makeUIView(context: Context) -> LightweightCharts {
        let chart = LightweightCharts()
        let options = ChartOptions(
            layout: LayoutOptions(
                background: .solid(color: ChartColor(rawValue: "#050F20")),
                textColor: ChartColor(rawValue: "#8FB3D4")
            )
        )
        chart.applyOptions(options: options)
        return chart
    }

    func updateUIView(_ uiView: LightweightCharts, context: Context) {
        let series = uiView.addCandlestickSeries(options: CandlestickSeriesOptions(
            upColor: ChartColor(rawValue: "#1EF5A8"),
            downColor: ChartColor(rawValue: "#FF4D5E"),
            wickUpColor: ChartColor(rawValue: "#1EF5A8"),
            wickDownColor: ChartColor(rawValue: "#FF4D5E")
        ))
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
            let marker = SeriesMarker(
                time: .utc(timestamp: last.openTime),
                position: .aboveBar,
                shape: .arrowDown,
                color: ChartColor(rawValue: "#29D6FF"),
                text: "SMC"
            )
            series.setMarkers(data: [marker])
        }
    }
}
