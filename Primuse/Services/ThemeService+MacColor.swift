#if os(macOS)
import AppKit
import SwiftUI

extension ThemeService {
    /// Resolves `nsColor` into `.sRGB` under the requested `NSAppearance` without
    /// invoking RGB/HSB accessors on catalog or pattern colors that would raise
    /// an uncatchable `NSInvalidArgumentException`.
    private nonisolated static func macResolvedSRGB(
        _ nsColor: NSColor,
        appearanceName: NSAppearance.Name
    ) -> NSColor? {
        if let appearance = NSAppearance(named: appearanceName) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = nsColor.usingColorSpace(.sRGB)
            }
            if let resolved { return resolved }
        }
        return nsColor.usingColorSpace(.sRGB)
    }

    private nonisolated static func macContrastingNSColor(for rgb: NSColor) -> NSColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func linearize(_ component: CGFloat) -> CGFloat {
            component <= 0.04045
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linearize(red)
            + 0.7152 * linearize(green)
            + 0.0722 * linearize(blue)
        return luminance > 0.179 ? .black : .white
    }

    private nonisolated static func macDarkenedNSColor(
        for rgb: NSColor,
        factor: CGFloat
    ) -> NSColor {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let darkened = NSColor(hue: h, saturation: s, brightness: max(0, b * factor), alpha: 1)
        return darkened.usingColorSpace(.sRGB) ?? darkened
    }

    nonisolated static func macContrastingForeground(for color: Color) -> Color {
        let nsColor = NSColor(color)
        let light = macResolvedSRGB(nsColor, appearanceName: .aqua)
        let dark = macResolvedSRGB(nsColor, appearanceName: .darkAqua)
        guard let light, let dark else {
            guard let single = light ?? dark else { return .white }
            return Color(nsColor: macContrastingNSColor(for: single))
        }
        let onLight = macContrastingNSColor(for: light)
        let onDark = macContrastingNSColor(for: dark)
        if onLight == onDark {
            return Color(nsColor: onLight)
        }
        return Color(nsColor: NSColor(name: nil) { @Sendable appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? onDark : onLight
        })
    }

    nonisolated static func macDarken(_ color: Color, factor: CGFloat) -> Color {
        let nsColor = NSColor(color)
        let light = macResolvedSRGB(nsColor, appearanceName: .aqua)
        let dark = macResolvedSRGB(nsColor, appearanceName: .darkAqua)
        guard let light, let dark else {
            guard let single = light ?? dark else { return color }
            return Color(nsColor: macDarkenedNSColor(for: single, factor: factor))
        }
        let darkenedLight = macDarkenedNSColor(for: light, factor: factor)
        let darkenedDark = macDarkenedNSColor(for: dark, factor: factor)
        if darkenedLight == darkenedDark {
            return Color(nsColor: darkenedLight)
        }
        return Color(nsColor: NSColor(name: nil) { @Sendable appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkenedDark : darkenedLight
        })
    }
}
#endif
