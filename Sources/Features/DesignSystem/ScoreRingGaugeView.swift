import SwiftUI

/// Static-stroke circular gauge for Setup Quality (0–100) and OTC Toxic Radar (0–100).
/// Zero idle animations, monospaced tabular integer center readout.
public struct ScoreRingGaugeView: View {
    public enum Mode {
        case quality
        case toxicRadar
    }

    public let score: Double
    public let size: CGFloat
    public let mode: Mode

    public init(score: Double, size: CGFloat = 44, mode: Mode = .quality) {
        self.score = min(max(score, 0), 100)
        self.size = size
        self.mode = mode
    }

    private var strokeStyle: AnyShapeStyle {
        switch mode {
        case .quality:
            return AnyShapeStyle(ArcticGlassTheme.callGradient)
        case .toxicRadar:
            if score >= 65 {
                return AnyShapeStyle(ArcticGlassTheme.putCrimson)
            } else if score >= 35 {
                return AnyShapeStyle(ArcticGlassTheme.armingAmber)
            } else {
                return AnyShapeStyle(ArcticGlassTheme.callMint)
            }
        }
    }

    public var body: some View {
        ZStack {
            Circle()
                .stroke(ArcticGlassTheme.gaugeTrack, lineWidth: 4.5)

            Circle()
                .trim(from: 0, to: score / 100.0)
                .stroke(strokeStyle, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                .rotationEffect(.degrees(-90))

            Text("\(Int(round(score)))")
                .font(.system(size: size * 0.32, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(ArcticGlassTheme.textPrimary)
        }
        .frame(width: size, height: size)
        .shadow(
            color: (mode == .quality && score >= 75) ? ArcticGlassTheme.callMint.opacity(0.22) : .clear,
            radius: 10
        )
    }
}
