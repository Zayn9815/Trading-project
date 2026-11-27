import Foundation
import CoreGraphics
import CoreVideo
import UIKit

/// CoreGraphics 480x270 (16:9) Arctic Glass high-contrast PiP HUD frame drawer.
/// Renders into an IOSurface-backed `CVPixelBuffer` with zero GPU overhead and zero idle animation.
public enum HUDGraphicsRenderer {
    public static let width = 480
    public static let height = 270

    public static func render(model: HUDRenderModel, into pixelBuffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }

        // Flip coordinate system to top-left origin for clean UIKit/CoreGraphics text drawing
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)

        // Deep sapphire base background (#050F20 -> #0B2242)
        UIColor(red: 0.020, green: 0.059, blue: 0.125, alpha: 1.0).setFill()
        ctx.fill(rect)

        // Semantic accent color
        let accent: UIColor
        let headline: String
        let subtitle: String
        var showIntrabarTag = false

        switch model.armingState {
        case .confirmed(let sig, _):
            accent = (sig.direction == .call)
                ? UIColor(red: 0.118, green: 0.961, blue: 0.659, alpha: 1.0) // #1EF5A8
                : UIColor(red: 1.0, green: 0.302, blue: 0.369, alpha: 1.0)   // #FF4D5E
            headline = sig.direction == .call ? "CALL  \(sig.displayName)" : "PUT  \(sig.displayName)"
            subtitle = "EXP \(sig.bucket.expiryHorizon.shortLabel)  |  EV \(String(format: "+%.1f%%", sig.expectedValue * 100))  |  Q \(Int(sig.setupQualityScore))"
            showIntrabarTag = sig.requiresIntrabarWarning
        case .arming(let cand, let sec):
            accent = UIColor(red: 1.0, green: 0.690, blue: 0.125, alpha: 1.0) // #FFB020
            headline = "ARMING  \(cand.displayName)  T-\(sec)s"
            subtitle = "\(cand.direction.rawValue.uppercased())  |  EXP \(cand.bucket.expiryHorizon.shortLabel)"
            showIntrabarTag = cand.requiresIntrabarWarning
        case .aborted(let sym, let reason):
            accent = UIColor(red: 1.0, green: 0.302, blue: 0.369, alpha: 1.0)
            headline = "ABORTED  \(sym)"
            subtitle = reason
        case .disciplineTelemetryOnly(let reason):
            accent = UIColor(red: 0.161, green: 0.839, blue: 1.0, alpha: 1.0)
            headline = "DISCIPLINE MODE"
            subtitle = reason
        case .scanning:
            accent = UIColor(red: 0.161, green: 0.839, blue: 1.0, alpha: 1.0) // #29D6FF
            headline = "SCANNING"
            subtitle = model.scanningSummaryLabel
        }

        // Top 4px luminous peripheral bezel
        accent.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 5))

        // Border stroke: dashed amber in Demo mode, solid specular ice in Real mode
        let cardRect = rect.insetBy(dx: 10, dy: 12)
        let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 16)
        UIColor(red: 0.051, green: 0.122, blue: 0.220, alpha: 0.92).setFill()
        cardPath.fill()

        if model.accountIsDemo {
            UIColor(red: 1.0, green: 0.690, blue: 0.125, alpha: 0.85).setStroke()
            let dashes: [CGFloat] = [8, 5]
            cardPath.setLineDash(dashes, count: 2, phase: 0)
            cardPath.lineWidth = 2.0
        } else {
            accent.withAlphaComponent(0.75).setStroke()
            cardPath.lineWidth = 1.5
        }
        cardPath.stroke()

        // Top header bar: Mode badge + Health + Countdown
        let modeText = model.accountIsDemo ? "DEMO" : "REAL"
        let modeColor = model.accountIsDemo
            ? UIColor(red: 1.0, green: 0.690, blue: 0.125, alpha: 1.0)
            : UIColor(red: 0.118, green: 0.961, blue: 0.659, alpha: 1.0)
        drawText(modeText, in: CGRect(x: 24, y: 24, width: 90, height: 24), font: .systemFont(ofSize: 15, weight: .heavy), color: modeColor)

        if let cd = model.countdownSeconds {
            let cdStr = "\(cd)s"
            drawText(cdStr, in: CGRect(x: 340, y: 20, width: 116, height: 34), font: .monospacedDigitSystemFont(ofSize: 28, weight: .bold), color: accent, alignment: .right)
        }

        // Main headline
        drawText(headline, in: CGRect(x: 24, y: 84, width: 432, height: 48), font: .systemFont(ofSize: 30, weight: .heavy), color: .white)

        // Subtitle
        drawText(subtitle, in: CGRect(x: 24, y: 142, width: 432, height: 30), font: .monospacedDigitSystemFont(ofSize: 17, weight: .semibold), color: UIColor(red: 0.561, green: 0.702, blue: 0.831, alpha: 1.0))

        // Warning / Intrabar / Health Footer
        var footerText = model.activeTickSource == .derivReference ? "REF-PRICED (DERIV)  |  " : ""
        if showIntrabarTag {
            footerText += "INTRABAR - CAN REPAINT"
        } else if case .signalsDisabled(let reason) = model.healthState {
            footerText = "SIGNALS DISABLED: \(reason)"
        } else if case .riskGuardBlind = model.healthState {
            footerText = "ORDER TELEMETRY DEGRADED"
        } else if let drift = model.reflexDriftAdvisory {
            footerText = drift
        } else {
            footerText += "KRYOS SIGNAL  |  NON-TRADING HUD"
        }

        let footerColor: UIColor = (showIntrabarTag || model.healthState != .healthy)
            ? UIColor(red: 1.0, green: 0.690, blue: 0.125, alpha: 1.0)
            : UIColor(red: 0.353, green: 0.490, blue: 0.624, alpha: 1.0)
        drawText(footerText, in: CGRect(x: 24, y: 214, width: 432, height: 24), font: .systemFont(ofSize: 13, weight: .bold), color: footerColor)
    }

    private static func drawText(
        _ text: String,
        in rect: CGRect,
        font: UIFont,
        color: UIColor,
        alignment: NSTextAlignment = .left
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }
}
