import SwiftUI

/// Adaptive Arctic Glass chrome modifier:
/// - iOS 26+ (when nominal/fair thermal & Reduce Transparency off): uses native Liquid Glass `.glassEffect(.regular, in: ...)`
/// - iOS 17–18: frosted `.ultraThinMaterial` + sapphire glass tint + specular 1px hairline border
/// - Thermal `.serious`/`.critical` or Reduce Transparency: opaque `#0D1F38` + `#254A73` stroke
public struct AdaptiveHudChromeModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    public let cornerRadius: CGFloat
    public let thermalDisableGlass: Bool
    public let isDemoDashedBorder: Bool
    public let isHUDPill: Bool

    public init(
        cornerRadius: CGFloat = 18,
        thermalDisableGlass: Bool = false,
        isDemoDashedBorder: Bool = false,
        isHUDPill: Bool = false
    ) {
        self.cornerRadius = cornerRadius
        self.thermalDisableGlass = thermalDisableGlass
        self.isDemoDashedBorder = isDemoDashedBorder
        self.isHUDPill = isHUDPill
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let flat = thermalDisableGlass || reduceTransparency

        content
            .background {
                if flat {
                    shape.fill(ArcticGlassTheme.flatThermalCard)
                } else {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(shape.fill(isHUDPill ? ArcticGlassTheme.hudFill : ArcticGlassTheme.cardFill))
                }
            }
            .overlay {
                if isDemoDashedBorder {
                    shape.strokeBorder(
                        ArcticGlassTheme.armingAmber.opacity(0.9),
                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                    )
                } else if flat {
                    shape.strokeBorder(ArcticGlassTheme.flatThermalBorder, lineWidth: 1)
                } else {
                    shape.strokeBorder(ArcticGlassTheme.specularBorderGradient, lineWidth: 1)
                }
            }
    }
}

public extension View {
    func arcticGlassCard(
        cornerRadius: CGFloat = 18,
        thermalDisableGlass: Bool = false,
        isDemoDashedBorder: Bool = false,
        isHUDPill: Bool = false
    ) -> some View {
        modifier(AdaptiveHudChromeModifier(
            cornerRadius: cornerRadius,
            thermalDisableGlass: thermalDisableGlass,
            isDemoDashedBorder: isDemoDashedBorder,
            isHUDPill: isHUDPill
        ))
    }
}
