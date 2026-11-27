import SwiftUI

public enum ArcticGlassTheme {
    public static let canvasTop = Color(red: 0.020, green: 0.059, blue: 0.125)
    public static let canvasMid = Color(red: 0.043, green: 0.133, blue: 0.259)
    public static let canvasBottom = Color(red: 0.055, green: 0.200, blue: 0.337)
    public static let flatThermalCanvas = Color(red: 0.024, green: 0.075, blue: 0.149)
    public static let ambientAura = Color(red: 0.098, green: 0.533, blue: 0.722)

    public static let cardFill = Color(red: 0.043, green: 0.114, blue: 0.220).opacity(0.62)
    public static let hudFill = Color(red: 0.051, green: 0.141, blue: 0.271).opacity(0.72)
    public static let flatThermalCard = Color(red: 0.051, green: 0.122, blue: 0.220)
    public static let flatThermalBorder = Color(red: 0.145, green: 0.290, blue: 0.451)

    public static let specularBorderGradient = LinearGradient(
        colors: [
            Color(red: 0.549, green: 0.882, blue: 1.0).opacity(0.32),
            Color(red: 0.549, green: 0.882, blue: 1.0).opacity(0.12),
            Color.white.opacity(0.05)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let callMint = Color(red: 0.118, green: 0.961, blue: 0.659)
    public static let iceCyan = Color(red: 0.161, green: 0.839, blue: 1.0)
    public static let activeChipCyan = Color(red: 0.235, green: 0.890, blue: 1.0)
    public static let putCrimson = Color(red: 1.0, green: 0.302, blue: 0.369)
    public static let armingAmber = Color(red: 1.0, green: 0.690, blue: 0.125)
    public static let badgeViolet = Color(red: 0.482, green: 0.424, blue: 1.0)

    public static let callGradient = LinearGradient(
        colors: [callMint, iceCyan],
        startPoint: .leading,
        endPoint: .trailing
    )

    public static let strategyBadgeGradient = LinearGradient(
        colors: [badgeViolet, iceCyan],
        startPoint: .leading,
        endPoint: .trailing
    )

    public static let textPrimary = Color(red: 0.957, green: 0.976, blue: 1.0)
    public static let textSecondary = Color(red: 0.561, green: 0.702, blue: 0.831)
    public static let textMuted = Color(red: 0.353, green: 0.490, blue: 0.624)
    public static let gaugeTrack = Color(red: 0.110, green: 0.231, blue: 0.388)

    public static func atmosphereBackground(flatThermal: Bool) -> some View {
        Group {
            if flatThermal {
                flatThermalCanvas
            } else {
                ZStack(alignment: .topLeading) {
                    LinearGradient(
                        stops: [
                            .init(color: canvasTop, location: 0.0),
                            .init(color: canvasMid, location: 0.48),
                            .init(color: canvasBottom, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    RadialGradient(
                        colors: [ambientAura.opacity(0.14), Color.clear],
                        center: .topLeading,
                        startRadius: 10,
                        endRadius: 260
                    )
                }
            }
        }
        .ignoresSafeArea()
    }
}
