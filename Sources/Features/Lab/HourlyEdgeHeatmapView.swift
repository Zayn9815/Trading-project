import SwiftUI

public enum HeatmapMetric: String, CaseIterable, Identifiable {
    case otcToxicityL5R = "OTC L5R / Toxicity"
    case medianLivePayout = "Median Payout %"
    case shadowWinRate = "Shadow Win Rate"

    public var id: String { rawValue }
}

public struct HourlyEdgeCell: Sendable, Equatable {
    public let weekday: Int // 0 = Sun ... 6 = Sat
    public let utcHour: Int // 0...23
    public let value: Double // normalized 0...1 (higher = better edge)
    public let sampleCount: Int
}

/// v1.4 24x7 UTC "Golden Hours vs. Kill Zones" Sapphire Heatmap.
/// Pure native SwiftUI `Canvas` (zero idle animations, zero third-party libraries).
/// Highlights top 3 Golden Hours (icy-mint outline) and worst 3 Kill Zones (frosted crimson).
public struct HourlyEdgeHeatmapView: View {
    public let cells: [HourlyEdgeCell]
    @Binding public var metric: HeatmapMetric
    public let flatThermal: Bool

    private let weekdayLabels = ["S", "M", "T", "W", "T", "F", "S"]

    public init(cells: [HourlyEdgeCell], metric: Binding<HeatmapMetric>, flatThermal: Bool = false) {
        self.cells = cells
        self._metric = metric
        self.flatThermal = flatThermal
    }

    private var goldenHours: Set<String> {
        let ranked = cells.filter { $0.sampleCount > 0 }.sorted { $0.value > $1.value }
        return Set(ranked.prefix(3).map { "\($0.weekday)-\($0.utcHour)" })
    }

    private var killZones: Set<String> {
        let ranked = cells.filter { $0.sampleCount > 0 }.sorted { $0.value < $1.value }
        return Set(ranked.prefix(3).map { "\($0.weekday)-\($0.utcHour)" })
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("24x7 UTC GOLDEN HOURS vs. KILL ZONES")
                    .font(.system(size: 11.5, weight: .heavy))
                    .tracking(0.7)
                    .foregroundStyle(ArcticGlassTheme.iceCyan)
                Spacer()
                HStack(spacing: 8) {
                    legendDot(color: ArcticGlassTheme.callMint, label: "Golden")
                    legendDot(color: ArcticGlassTheme.putCrimson, label: "Kill")
                }
            }

            Picker("Metric", selection: $metric) {
                ForEach(HeatmapMetric.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            let lookup = Dictionary(uniqueKeysWithValues: cells.map { ("\($0.weekday)-\($0.utcHour)", $0) })
            let top3 = goldenHours
            let worst3 = killZones

            HStack(alignment: .top, spacing: 4) {
                VStack(spacing: 3) {
                    ForEach(0..<7, id: \.self) { day in
                        Text(weekdayLabels[day])
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(ArcticGlassTheme.textMuted)
                            .frame(width: 14, height: 14)
                    }
                }

                Canvas { ctx, size in
                    let cols = 24
                    let rows = 7
                    let gap: CGFloat = 2
                    let cellW = (size.width - CGFloat(cols - 1) * gap) / CGFloat(cols)
                    let cellH = (size.height - CGFloat(rows - 1) * gap) / CGFloat(rows)

                    for d in 0..<rows {
                        for h in 0..<cols {
                            let key = "\(d)-\(h)"
                            let cell = lookup[key]
                            let rect = CGRect(
                                x: CGFloat(h) * (cellW + gap),
                                y: CGFloat(d) * (cellH + gap),
                                width: cellW,
                                height: cellH
                            )
                            let path = Path(roundedRect: rect, cornerRadius: 2.5)
                            let fill: Color
                            if let c = cell, c.sampleCount > 0 {
                                if c.value >= 0.65 {
                                    fill = ArcticGlassTheme.callMint.opacity(0.25 + 0.55 * c.value)
                                } else if c.value <= 0.35 {
                                    fill = ArcticGlassTheme.putCrimson.opacity(0.30 + 0.50 * (1.0 - c.value))
                                } else {
                                    fill = ArcticGlassTheme.iceCyan.opacity(0.22)
                                }
                            } else {
                                fill = ArcticGlassTheme.gaugeTrack.opacity(0.45)
                            }
                            ctx.fill(path, with: .color(fill))

                            if top3.contains(key) {
                                ctx.stroke(path, with: .color(ArcticGlassTheme.callMint), lineWidth: 1.2)
                            } else if worst3.contains(key) {
                                ctx.stroke(path, with: .color(ArcticGlassTheme.putCrimson), lineWidth: 1.2)
                            }
                        }
                    }
                }
                .frame(height: 118)
            }

            HStack {
                Text("00h UTC")
                Spacer()
                Text("08h")
                Spacer()
                Text("16h")
                Spacer()
                Text("23h")
            }
            .font(.system(size: 9.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(ArcticGlassTheme.textMuted)
            .padding(.leading, 18)
        }
        .padding(14)
        .arcticGlassCard(thermalDisableGlass: flatThermal)
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ArcticGlassTheme.textSecondary)
        }
    }
}
