import Foundation
import LightweightCharts

/// Isolated from SwiftUI imports: SwiftUI exposes its own `LayoutOptions` type
/// that would otherwise shadow `LightweightCharts.LayoutOptions`.
enum KryosChartStyle {
    static func chartOptions() -> ChartOptions {
        ChartOptions(
            layout: LayoutOptions(
                background: .solid(color: "#050F20"),
                textColor: "#8FB3D4"
            )
        )
    }

    static func candlestickOptions() -> CandlestickSeriesOptions {
        CandlestickSeriesOptions(
            upColor: "#1EF5A8",
            downColor: "#FF4D5E",
            wickUpColor: "#1EF5A8",
            wickDownColor: "#FF4D5E"
        )
    }

    static func smcMarker(at time: Double) -> SeriesMarker {
        SeriesMarker(
            time: .utc(timestamp: time),
            position: .aboveBar,
            shape: .arrowDown,
            color: "#29D6FF",
            text: "SMC"
        )
    }
}
