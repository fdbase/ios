import Foundation
import SwiftUI

/// WCAG 2.1 relative luminance and contrast helpers operating purely on `ToneColorValue`
/// without hardcoded color literals.
public enum ToneContrast: Sendable {
    public static let minTextContrast: Double = 4.5
    public static let minNonTextContrast: Double = 3.0

    public static func relativeLuminance(of color: ToneColorValue) -> Double {
        let r = linearizeChannel(color.srgbRed)
        let g = linearizeChannel(color.srgbGreen)
        let b = linearizeChannel(color.srgbBlue)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    public static func contrastRatio(
        foreground: ToneColorValue,
        background: ToneColorValue
    ) -> Double {
        let effectiveFg: ToneColorValue
        if foreground.alpha < 1.0 {
            effectiveFg = compositeOver(foreground: foreground, background: background)
        } else {
            effectiveFg = foreground
        }
        let l1 = relativeLuminance(of: effectiveFg)
        let l2 = relativeLuminance(of: background)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Picks the higher-contrast Tone ink (`#FFFFFF` vs `#09090B`) for a given solid background.
    public static func bestInk(on background: ToneColorValue) -> ToneColorValue {
        let lightInk = ToneTokens.Colors.inkOnPrimary.light
        let darkInk = ToneTokens.Colors.ink.light
        let lightContrast = contrastRatio(foreground: lightInk, background: background)
        let darkContrast = contrastRatio(foreground: darkInk, background: background)
        return lightContrast >= darkContrast ? lightInk : darkInk
    }

    private static func linearizeChannel(_ channel: Double) -> Double {
        let clamped = min(max(channel, 0.0), 1.0)
        if clamped <= 0.04045 {
            return clamped / 12.92
        }
        return pow((clamped + 0.055) / 1.055, 2.4)
    }

    private static func compositeOver(
        foreground: ToneColorValue,
        background: ToneColorValue
    ) -> ToneColorValue {
        let a = min(max(foreground.alpha, 0.0), 1.0)
        let invA = 1.0 - a
        let r = min(max(foreground.srgbRed * a + background.srgbRed * invA, 0.0), 1.0)
        let g = min(max(foreground.srgbGreen * a + background.srgbGreen * invA, 0.0), 1.0)
        let b = min(max(foreground.srgbBlue * a + background.srgbBlue * invA, 0.0), 1.0)
        return ToneColorValue(
            hex: ToneColorParser.formatHex(red: r, green: g, blue: b, alpha: 1.0),
            srgbRed: r,
            srgbGreen: g,
            srgbBlue: b,
            alpha: 1.0
        )
    }
}

/// Strict CSS color allowlist parser aligned with `server/internal/core/brand/inject.go`
/// and `docs/TONE_UI_MOBILE_SPEC.md` §5.3.
///
/// Accepts ONLY:
/// - `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`
/// - `rgb(...)`, `rgba(...)`, `hsl(...)`, `hsla(...)`, `oklch(...)`
public enum ToneColorParser: Sendable {
    private static let hexAllowlistPattern = #"^#([0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"#
    private static let funcAllowlistPattern = #"^(oklch|rgb|rgba|hsl|hsla)\([0-9a-zA-Z.,%\s/+-]{1,64}\)$"#
    private static let hexAllowlistRegex = try? NSRegularExpression(pattern: hexAllowlistPattern)
    private static let funcAllowlistRegex = try? NSRegularExpression(pattern: funcAllowlistPattern)

    public static func isAllowlisted(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        return matches(trimmed, regex: hexAllowlistRegex)
            || matches(trimmed.lowercased(), regex: funcAllowlistRegex)
    }

    public static func parse(_ raw: String?) -> ToneColorValue? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              isAllowlisted(trimmed) else {
            return nil
        }
        if trimmed.hasPrefix("#") {
            return parseHex(trimmed)
        }
        let lower = trimmed.lowercased()
        guard let openIdx = lower.firstIndex(of: "("),
              let closeIdx = lower.lastIndex(of: ")"),
              openIdx > lower.startIndex,
              lower.index(after: closeIdx) == lower.endIndex else {
            return nil
        }
        let fn = String(lower[..<openIdx])
        let args = String(lower[lower.index(after: openIdx)..<closeIdx])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch fn {
        case "rgb", "rgba":
            return parseRGB(args)
        case "hsl", "hsla":
            return parseHSL(args)
        case "oklch":
            return parseOKLCH(args)
        default:
            return nil
        }
    }

    static func formatHex(red: Double, green: Double, blue: Double, alpha: Double) -> String {
        let r = Int((min(max(red, 0.0), 1.0) * 255.0).rounded())
        let g = Int((min(max(green, 0.0), 1.0) * 255.0).rounded())
        let b = Int((min(max(blue, 0.0), 1.0) * 255.0).rounded())
        let a = Int((min(max(alpha, 0.0), 1.0) * 255.0).rounded())
        if a >= 255 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    // MARK: - Private Parsers

    private static func matches(_ text: String, regex: NSRegularExpression?) -> Bool {
        guard let regex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func parseHex(_ hex: String) -> ToneColorValue? {
        let digits = Array(hex.dropFirst())
        switch digits.count {
        case 3:
            guard let r = expandNibble(digits[0]),
                  let g = expandNibble(digits[1]),
                  let b = expandNibble(digits[2]) else { return nil }
            return makeValue(r: r, g: g, b: b, a: 1.0)
        case 4:
            guard let r = expandNibble(digits[0]),
                  let g = expandNibble(digits[1]),
                  let b = expandNibble(digits[2]),
                  let a = expandNibble(digits[3]) else { return nil }
            return makeValue(r: r, g: g, b: b, a: a)
        case 6:
            guard let r = parseByte(digits[0], digits[1]),
                  let g = parseByte(digits[2], digits[3]),
                  let b = parseByte(digits[4], digits[5]) else { return nil }
            return makeValue(r: r, g: g, b: b, a: 1.0)
        case 8:
            guard let r = parseByte(digits[0], digits[1]),
                  let g = parseByte(digits[2], digits[3]),
                  let b = parseByte(digits[4], digits[5]),
                  let a = parseByte(digits[6], digits[7]) else { return nil }
            return makeValue(r: r, g: g, b: b, a: a)
        default:
            return nil
        }
    }

    private static func expandNibble(_ ch: Character) -> Double? {
        guard let v = Int(String(ch), radix: 16) else { return nil }
        return Double((v << 4) | v) / 255.0
    }

    private static func parseByte(_ hi: Character, _ lo: Character) -> Double? {
        guard let v = Int(String([hi, lo]), radix: 16) else { return nil }
        return Double(v) / 255.0
    }

    private static func splitComponentsAndAlpha(_ args: String) -> ([String], String?)? {
        if args.contains(",") {
            if args.contains("/") { return nil }
            let parts = args
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.contains(where: \.isEmpty) { return nil }
            switch parts.count {
            case 3:
                return (parts, nil)
            case 4:
                return (Array(parts.prefix(3)), parts[3])
            default:
                return nil
            }
        }
        let slashParts = args.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if slashParts.count > 2 { return nil }
        let comps = slashParts[0]
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        if comps.count != 3 { return nil }
        if slashParts.count == 2 {
            let alpha = slashParts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if alpha.isEmpty { return nil }
            return (comps, alpha)
        }
        return (comps, nil)
    }

    private static func parseAlpha(_ token: String?) -> Double? {
        guard let token else { return 1.0 }
        if token.hasSuffix("%") {
            guard let pct = Double(token.dropLast()), pct.isFinite else { return nil }
            return min(max(pct / 100.0, 0.0), 1.0)
        }
        guard let raw = Double(token), raw.isFinite else { return nil }
        return min(max(raw, 0.0), 1.0)
    }

    private static func parseRGB(_ args: String) -> ToneColorValue? {
        guard let (comps, alphaToken) = splitComponentsAndAlpha(args),
              let r = parseRGBChannel(comps[0]),
              let g = parseRGBChannel(comps[1]),
              let b = parseRGBChannel(comps[2]),
              let a = parseAlpha(alphaToken) else {
            return nil
        }
        return makeValue(r: r, g: g, b: b, a: a)
    }

    private static func parseRGBChannel(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            guard let pct = Double(token.dropLast()), pct.isFinite else { return nil }
            return min(max(pct / 100.0, 0.0), 1.0)
        }
        guard let value = Double(token), value.isFinite else { return nil }
        return min(max(value / 255.0, 0.0), 1.0)
    }

    private static func parseAngleDegrees(_ token: String) -> Double? {
        if token.hasSuffix("deg") {
            return Double(token.dropLast(3)).flatMap { $0.isFinite ? $0 : nil }
        }
        if token.hasSuffix("rad") {
            return Double(token.dropLast(3)).flatMap { $0.isFinite ? $0 * 180.0 / .pi : nil }
        }
        if token.hasSuffix("turn") {
            return Double(token.dropLast(4)).flatMap { $0.isFinite ? $0 * 360.0 : nil }
        }
        if token.hasSuffix("grad") {
            return Double(token.dropLast(4)).flatMap { $0.isFinite ? $0 * 0.9 : nil }
        }
        return Double(token).flatMap { $0.isFinite ? $0 : nil }
    }

    private static func parseHSL(_ args: String) -> ToneColorValue? {
        guard let (comps, alphaToken) = splitComponentsAndAlpha(args),
              let hDeg = parseAngleDegrees(comps[0]),
              comps[1].hasSuffix("%"),
              comps[2].hasSuffix("%"),
              let rawS = Double(comps[1].dropLast()), rawS.isFinite,
              let rawL = Double(comps[2].dropLast()), rawL.isFinite,
              let a = parseAlpha(alphaToken) else {
            return nil
        }

        let s = min(max(rawS, 0.0), 100.0) / 100.0
        let l = min(max(rawL, 0.0), 100.0) / 100.0
        let h = (hDeg.truncatingRemainder(dividingBy: 360.0) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)
        let c = (1.0 - abs(2.0 * l - 1.0)) * s
        let x = c * (1.0 - abs((h / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = l - c / 2.0

        let (rp, gp, bp): (Double, Double, Double)
        switch h {
        case ..<60.0:
            (rp, gp, bp) = (c, x, 0.0)
        case ..<120.0:
            (rp, gp, bp) = (x, c, 0.0)
        case ..<180.0:
            (rp, gp, bp) = (0.0, c, x)
        case ..<240.0:
            (rp, gp, bp) = (0.0, x, c)
        case ..<300.0:
            (rp, gp, bp) = (x, 0.0, c)
        default:
            (rp, gp, bp) = (c, 0.0, x)
        }
        return makeValue(r: rp + m, g: gp + m, b: bp + m, a: a)
    }

    private static func parseOKLCH(_ args: String) -> ToneColorValue? {
        guard let (comps, alphaToken) = splitComponentsAndAlpha(args) else { return nil }

        let l: Double
        if comps[0].hasSuffix("%") {
            guard let pct = Double(comps[0].dropLast()), pct.isFinite else { return nil }
            l = pct / 100.0
        } else {
            guard let value = Double(comps[0]), value.isFinite else { return nil }
            l = value
        }
        guard l >= 0.0, l <= 1.0 else { return nil }

        let c: Double
        if comps[1].hasSuffix("%") {
            guard let pct = Double(comps[1].dropLast()), pct.isFinite else { return nil }
            c = pct * 0.004
        } else {
            guard let value = Double(comps[1]), value.isFinite else { return nil }
            c = value
        }
        guard c >= 0.0 else { return nil }

        guard let hDeg = parseAngleDegrees(comps[2]),
              let a = parseAlpha(alphaToken) else {
            return nil
        }

        let hRad = hDeg * .pi / 180.0
        let okA = c * cos(hRad)
        let okB = c * sin(hRad)

        let lPrime = l + 0.3963377774 * okA + 0.2158037573 * okB
        let mPrime = l - 0.1055613458 * okA - 0.0638541728 * okB
        let sPrime = l - 0.0894841775 * okA - 1.2914855480 * okB

        let lCubed = lPrime * lPrime * lPrime
        let mCubed = mPrime * mPrime * mPrime
        let sCubed = sPrime * sPrime * sPrime

        let linR = +4.0767416621 * lCubed - 3.3077115913 * mCubed + 0.2309699292 * sCubed
        let linG = -1.2684380046 * lCubed + 2.6097574011 * mCubed - 0.3413193965 * sCubed
        let linB = -0.0041960863 * lCubed - 0.7034186147 * mCubed + 1.7076147010 * sCubed

        // Transform unclamped linear sRGB (D65) -> linear Display P3 (D65) so wide-gamut
        // OKLCH brand overrides retain Display P3 chroma instead of clipping to sRGB.
        let linP3R = 0.8224621 * linR + 0.1775379 * linG
        let linP3G = 0.0331941 * linR + 0.9668059 * linG
        let linP3B = 0.0170827 * linR + 0.0723974 * linG + 0.9105199 * linB

        return makeValue(
            r: linearToSRGB(linR),
            g: linearToSRGB(linG),
            b: linearToSRGB(linB),
            a: a,
            p3R: linearToSRGB(linP3R),
            p3G: linearToSRGB(linP3G),
            p3B: linearToSRGB(linP3B)
        )
    }

    private static func linearToSRGB(_ linear: Double) -> Double {
        let clamped = min(max(linear, 0.0), 1.0)
        if clamped <= 0.0031308 {
            return 12.92 * clamped
        }
        return min(max(1.055 * pow(clamped, 1.0 / 2.4) - 0.055, 0.0), 1.0)
    }

    private static func makeValue(
        r: Double,
        g: Double,
        b: Double,
        a: Double,
        p3R: Double? = nil,
        p3G: Double? = nil,
        p3B: Double? = nil
    ) -> ToneColorValue {
        let cr = min(max(r, 0.0), 1.0)
        let cg = min(max(g, 0.0), 1.0)
        let cb = min(max(b, 0.0), 1.0)
        let ca = min(max(a, 0.0), 1.0)
        return ToneColorValue(
            hex: formatHex(red: cr, green: cg, blue: cb, alpha: ca),
            srgbRed: cr,
            srgbGreen: cg,
            srgbBlue: cb,
            alpha: ca,
            p3Red: p3R.map { min(max($0, 0.0), 1.0) },
            p3Green: p3G.map { min(max($0, 0.0), 1.0) },
            p3Blue: p3B.map { min(max($0, 0.0), 1.0) }
        )
    }
}

/// Standalone 10-slot enterprise brand / personal skin override matching `BrandPalette`
/// while keeping `ToneUI` 100% independent of `FDBCore`.
public struct ToneBrandOverride: Sendable, Equatable, Hashable {
    public let canvasLight: String?
    public let canvasDark: String?
    public let surfaceLight: String?
    public let surfaceDark: String?
    public let borderLight: String?
    public let borderDark: String?
    public let accentColor: String?
    public let accentColorDark: String?
    public let inkMutedLight: String?
    public let inkMutedDark: String?

    public init(
        canvasLight: String? = nil,
        canvasDark: String? = nil,
        surfaceLight: String? = nil,
        surfaceDark: String? = nil,
        borderLight: String? = nil,
        borderDark: String? = nil,
        accentColor: String? = nil,
        accentColorDark: String? = nil,
        inkMutedLight: String? = nil,
        inkMutedDark: String? = nil
    ) {
        self.canvasLight = canvasLight
        self.canvasDark = canvasDark
        self.surfaceLight = surfaceLight
        self.surfaceDark = surfaceDark
        self.borderLight = borderLight
        self.borderDark = borderDark
        self.accentColor = accentColor
        self.accentColorDark = accentColorDark
        self.inkMutedLight = inkMutedLight
        self.inkMutedDark = inkMutedDark
    }

    public func applySafely(to base: ToneColorPalette = .default) -> ToneColorPalette {
        let lightResolved = resolveScheme(
            baseBg: base.bg.light,
            baseSurface: base.bgSurface.light,
            baseCard: base.bgCard.light,
            baseBorder: base.border.light,
            baseInk: base.ink.light,
            baseInkMuted: base.inkMuted.light,
            baseAccent: base.accent.light,
            baseAccentSolid: base.accentSolid.light,
            baseAccentInk: base.accentInk.light,
            basePrimary: base.primary.light,
            baseInkOnPrimary: base.inkOnPrimary.light,
            baseInkOnAccent: base.inkOnAccent.light,
            rawCanvas: canvasLight,
            rawSurface: surfaceLight,
            rawBorder: borderLight,
            rawAccent: accentColor,
            rawInkMuted: inkMutedLight
        )

        let darkResolved = resolveScheme(
            baseBg: base.bg.dark,
            baseSurface: base.bgSurface.dark,
            baseCard: base.bgCard.dark,
            baseBorder: base.border.dark,
            baseInk: base.ink.dark,
            baseInkMuted: base.inkMuted.dark,
            baseAccent: base.accent.dark,
            baseAccentSolid: base.accentSolid.dark,
            baseAccentInk: base.accentInk.dark,
            basePrimary: base.primary.dark,
            baseInkOnPrimary: base.inkOnPrimary.dark,
            baseInkOnAccent: base.inkOnAccent.dark,
            rawCanvas: canvasDark,
            rawSurface: surfaceDark,
            rawBorder: borderDark,
            rawAccent: accentColorDark,
            rawInkMuted: inkMutedDark
        )

        var updated = base
        updated.bg = ToneAdaptiveColor(light: lightResolved.bg, dark: darkResolved.bg)
        updated.canvasBase = ToneAdaptiveColor(light: lightResolved.bg, dark: darkResolved.bg)
        updated.bgSurface = ToneAdaptiveColor(light: lightResolved.surface, dark: darkResolved.surface)
        updated.bgCard = ToneAdaptiveColor(light: lightResolved.card, dark: darkResolved.card)
        updated.border = ToneAdaptiveColor(light: lightResolved.border, dark: darkResolved.border)
        updated.inkMuted = ToneAdaptiveColor(light: lightResolved.inkMuted, dark: darkResolved.inkMuted)
        updated.accent = ToneAdaptiveColor(light: lightResolved.accent, dark: darkResolved.accent)
        updated.accentSolid = ToneAdaptiveColor(light: lightResolved.accentSolid, dark: darkResolved.accentSolid)
        updated.accentInk = ToneAdaptiveColor(light: lightResolved.accentInk, dark: darkResolved.accentInk)
        updated.primary = ToneAdaptiveColor(light: lightResolved.primary, dark: darkResolved.primary)
        updated.inkOnPrimary = ToneAdaptiveColor(light: lightResolved.inkOnPrimary, dark: darkResolved.inkOnPrimary)
        updated.inkOnAccent = ToneAdaptiveColor(light: lightResolved.inkOnAccent, dark: darkResolved.inkOnAccent)
        return updated
    }

    private struct SchemeResolution {
        let bg: ToneColorValue
        let surface: ToneColorValue
        let card: ToneColorValue
        let border: ToneColorValue
        let inkMuted: ToneColorValue
        let accent: ToneColorValue
        let accentSolid: ToneColorValue
        let accentInk: ToneColorValue
        let primary: ToneColorValue
        let inkOnPrimary: ToneColorValue
        let inkOnAccent: ToneColorValue
    }

    private func resolveScheme(
        baseBg: ToneColorValue,
        baseSurface: ToneColorValue,
        baseCard: ToneColorValue,
        baseBorder: ToneColorValue,
        baseInk: ToneColorValue,
        baseInkMuted: ToneColorValue,
        baseAccent: ToneColorValue,
        baseAccentSolid: ToneColorValue,
        baseAccentInk: ToneColorValue,
        basePrimary: ToneColorValue,
        baseInkOnPrimary: ToneColorValue,
        baseInkOnAccent: ToneColorValue,
        rawCanvas: String?,
        rawSurface: String?,
        rawBorder: String?,
        rawAccent: String?,
        rawInkMuted: String?
    ) -> SchemeResolution {
        let parsedCustomInkMuted = ToneColorParser.parse(rawInkMuted)
        let candidateCanvas = ToneColorParser.parse(rawCanvas).flatMap { candidate -> ToneColorValue? in
            let inkToCheck = parsedCustomInkMuted ?? baseInkMuted
            guard candidate.alpha >= 0.99,
                  ToneContrast.contrastRatio(foreground: baseInk, background: candidate) >= ToneContrast.minTextContrast,
                  ToneContrast.contrastRatio(foreground: inkToCheck, background: candidate) >= ToneContrast.minTextContrast else {
                return nil
            }
            return candidate
        }
        let resolvedBg = candidateCanvas ?? baseBg

        let candidateSurface = ToneColorParser.parse(rawSurface).flatMap { candidate -> ToneColorValue? in
            let inkToCheck = parsedCustomInkMuted ?? baseInkMuted
            guard candidate.alpha >= 0.99,
                  ToneContrast.contrastRatio(foreground: baseInk, background: candidate) >= ToneContrast.minTextContrast,
                  ToneContrast.contrastRatio(foreground: inkToCheck, background: candidate) >= ToneContrast.minTextContrast else {
                return nil
            }
            return candidate
        }
        let resolvedSurface = candidateSurface ?? baseSurface
        let resolvedCard = candidateSurface ?? baseCard

        let candidateBorder = ToneColorParser.parse(rawBorder).flatMap { candidate -> ToneColorValue? in
            guard candidate.alpha > 0.0,
                  !isVisuallySameSRGB(candidate, resolvedBg),
                  !isVisuallySameSRGB(candidate, resolvedSurface) else {
                return nil
            }
            return candidate
        }
        let resolvedBorder = candidateBorder ?? baseBorder

        let candidateInkMuted = ToneColorParser.parse(rawInkMuted).flatMap { candidate -> ToneColorValue? in
            guard candidate.alpha > 0.0,
                  ToneContrast.contrastRatio(foreground: candidate, background: resolvedBg) >= ToneContrast.minTextContrast,
                  ToneContrast.contrastRatio(foreground: candidate, background: resolvedSurface) >= ToneContrast.minTextContrast else {
                return nil
            }
            return candidate
        }
        let resolvedInkMuted = candidateInkMuted ?? baseInkMuted

        let resolvedAccentPair: (ToneColorValue, ToneColorValue)? = ToneColorParser.parse(rawAccent).flatMap { candidate in
            guard candidate.alpha >= 0.99,
                  ToneContrast.contrastRatio(foreground: candidate, background: resolvedBg) >= ToneContrast.minNonTextContrast,
                  ToneContrast.contrastRatio(foreground: candidate, background: resolvedSurface) >= ToneContrast.minNonTextContrast else {
                return nil
            }
            let bestInk = ToneContrast.bestInk(on: candidate)
            guard ToneContrast.contrastRatio(foreground: bestInk, background: candidate) >= ToneContrast.minTextContrast else {
                return nil
            }
            return (candidate, bestInk)
        }

        let resolvedAccent = resolvedAccentPair?.0
        let resolvedInkOnAccent = resolvedAccentPair?.1
        let resolvedAccentInk: ToneColorValue
        if let accent = resolvedAccent,
           ToneContrast.contrastRatio(foreground: accent, background: resolvedBg) >= ToneContrast.minTextContrast,
           ToneContrast.contrastRatio(foreground: accent, background: resolvedSurface) >= ToneContrast.minTextContrast {
            resolvedAccentInk = accent
        } else {
            resolvedAccentInk = baseAccentInk
        }

        return SchemeResolution(
            bg: resolvedBg,
            surface: resolvedSurface,
            card: resolvedCard,
            border: resolvedBorder,
            inkMuted: resolvedInkMuted,
            accent: resolvedAccent ?? baseAccent,
            accentSolid: resolvedAccent ?? baseAccentSolid,
            accentInk: resolvedAccentInk,
            primary: resolvedAccent ?? basePrimary,
            inkOnPrimary: resolvedInkOnAccent ?? baseInkOnPrimary,
            inkOnAccent: resolvedInkOnAccent ?? baseInkOnAccent
        )
    }

    private func isVisuallySameSRGB(_ lhs: ToneColorValue, _ rhs: ToneColorValue) -> Bool {
        let eps = 0.002
        return abs(lhs.srgbRed - rhs.srgbRed) < eps
            && abs(lhs.srgbGreen - rhs.srgbGreen) < eps
            && abs(lhs.srgbBlue - rhs.srgbBlue) < eps
            && abs(lhs.alpha - rhs.alpha) < eps
    }
}

/// Complete Tone UI v1.3 (`TN-BRAND-111`) adaptive color palette backed by generated `ToneTokens`.
public struct ToneColorPalette: Sendable, Hashable {
    public var bg: ToneAdaptiveColor
    public var canvasBase: ToneAdaptiveColor
    public var bgRecessed: ToneAdaptiveColor
    public var bgSubtle: ToneAdaptiveColor
    public var bgSidebar: ToneAdaptiveColor
    public var bgInput: ToneAdaptiveColor
    public var bgSurface: ToneAdaptiveColor
    public var bgCard: ToneAdaptiveColor
    public var bgPopover: ToneAdaptiveColor
    public var bgElevated: ToneAdaptiveColor
    public var bgStage: ToneAdaptiveColor
    public var bgBubble: ToneAdaptiveColor
    public var bgHover: ToneAdaptiveColor
    public var bgActive: ToneAdaptiveColor
    public var bgSelected: ToneAdaptiveColor
    public var bgDisabled: ToneAdaptiveColor
    public var bgMuted: ToneAdaptiveColor
    public var scrim: ToneAdaptiveColor

    public var ink: ToneAdaptiveColor
    public var inkSecondary: ToneAdaptiveColor
    public var inkMuted: ToneAdaptiveColor
    public var inkFaint: ToneAdaptiveColor
    public var inkDisabled: ToneAdaptiveColor

    public var primary: ToneAdaptiveColor
    public var primaryHover: ToneAdaptiveColor
    public var primaryActive: ToneAdaptiveColor
    public var inkOnPrimary: ToneAdaptiveColor

    public var secondary: ToneAdaptiveColor
    public var secondaryHover: ToneAdaptiveColor
    public var inkOnSecondary: ToneAdaptiveColor

    public var accent: ToneAdaptiveColor
    public var accentSolid: ToneAdaptiveColor
    public var accentHover: ToneAdaptiveColor
    public var accentInk: ToneAdaptiveColor
    public var accentSoft: ToneAdaptiveColor
    public var accentBorder: ToneAdaptiveColor
    public var inkOnAccent: ToneAdaptiveColor

    public var border: ToneAdaptiveColor
    public var borderSubtle: ToneAdaptiveColor
    public var borderControl: ToneAdaptiveColor
    public var borderHover: ToneAdaptiveColor
    public var borderStrong: ToneAdaptiveColor

    public var selectionBg: ToneAdaptiveColor
    public var selectionInk: ToneAdaptiveColor
    public var controlThumb: ToneAdaptiveColor
    public var controlTrack: ToneAdaptiveColor
    public var switchTrack: ToneAdaptiveColor

    public var success: ToneAdaptiveColor
    public var successSolid: ToneAdaptiveColor
    public var successInk: ToneAdaptiveColor
    public var successBorder: ToneAdaptiveColor
    public var successSoft: ToneAdaptiveColor
    public var inkOnSuccess: ToneAdaptiveColor

    public var warning: ToneAdaptiveColor
    public var warningSolid: ToneAdaptiveColor
    public var warningInk: ToneAdaptiveColor
    public var warningBorder: ToneAdaptiveColor
    public var warningSoft: ToneAdaptiveColor
    public var inkOnWarning: ToneAdaptiveColor

    public var danger: ToneAdaptiveColor
    public var dangerSolid: ToneAdaptiveColor
    public var dangerInk: ToneAdaptiveColor
    public var dangerBorder: ToneAdaptiveColor
    public var dangerSoft: ToneAdaptiveColor
    public var inkOnDanger: ToneAdaptiveColor

    public var info: ToneAdaptiveColor
    public var infoSolid: ToneAdaptiveColor
    public var infoInk: ToneAdaptiveColor
    public var infoBorder: ToneAdaptiveColor
    public var infoSoft: ToneAdaptiveColor
    public var inkOnInfo: ToneAdaptiveColor

    public var ai: ToneAdaptiveColor
    public var aiSolid: ToneAdaptiveColor
    public var aiInk: ToneAdaptiveColor
    public var aiBorder: ToneAdaptiveColor
    public var aiSoft: ToneAdaptiveColor
    public var inkOnAi: ToneAdaptiveColor

    public var glassMediaBg: ToneAdaptiveColor
    public var glassMediaBorder: ToneAdaptiveColor

    public var chart1: ToneAdaptiveColor
    public var chart2: ToneAdaptiveColor
    public var chart3: ToneAdaptiveColor
    public var chart4: ToneAdaptiveColor
    public var chart5: ToneAdaptiveColor
    public var chart6: ToneAdaptiveColor
    public var chart7: ToneAdaptiveColor
    public var chart8: ToneAdaptiveColor
    public var chartSeq1: ToneAdaptiveColor
    public var chartSeq2: ToneAdaptiveColor
    public var chartSeq3: ToneAdaptiveColor
    public var chartSeq4: ToneAdaptiveColor
    public var chartSeq5: ToneAdaptiveColor
    public var chartDivNeg: ToneAdaptiveColor
    public var chartDivMid: ToneAdaptiveColor
    public var chartDivPos: ToneAdaptiveColor

    public var chartSeries: [ToneAdaptiveColor] {
        [chart1, chart2, chart3, chart4, chart5, chart6, chart7, chart8]
    }

    public var chartSequential: [ToneAdaptiveColor] {
        [chartSeq1, chartSeq2, chartSeq3, chartSeq4, chartSeq5]
    }

    /// Resolves structural border token with automatic step-up when iOS Increase Contrast is enabled.
    public func resolvedBorderToken(
        subtle: Bool = false,
        contrast: ColorSchemeContrast = .standard
    ) -> ToneAdaptiveColor {
        if contrast == .increased {
            return subtle ? border : borderStrong
        }
        return subtle ? borderSubtle : border
    }

    public func borderColor(
        subtle: Bool = false,
        for colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard
    ) -> Color {
        resolvedBorderToken(subtle: subtle, contrast: contrast).color(for: colorScheme)
    }

    public func controlBorderColor(
        hasError: Bool = false,
        for colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard
    ) -> Color {
        if hasError {
            return danger.color(for: colorScheme)
        }
        return (contrast == .increased ? borderStrong : borderControl).color(for: colorScheme)
    }

    public func mutedInkColor(
        for colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard
    ) -> Color {
        (contrast == .increased ? inkSecondary : inkMuted).color(for: colorScheme)
    }

    public static let `default` = ToneColorPalette(
        bg: ToneTokens.Colors.bg,
        canvasBase: ToneTokens.Colors.canvasBase,
        bgRecessed: ToneTokens.Colors.bgRecessed,
        bgSubtle: ToneTokens.Colors.bgSubtle,
        bgSidebar: ToneTokens.Colors.bgSidebar,
        bgInput: ToneTokens.Colors.bgInput,
        bgSurface: ToneTokens.Colors.bgSurface,
        bgCard: ToneTokens.Colors.bgCard,
        bgPopover: ToneTokens.Colors.bgPopover,
        bgElevated: ToneTokens.Colors.bgElevated,
        bgStage: ToneTokens.Colors.bgStage,
        bgBubble: ToneTokens.Colors.bgBubble,
        bgHover: ToneTokens.Colors.bgHover,
        bgActive: ToneTokens.Colors.bgActive,
        bgSelected: ToneTokens.Colors.bgSelected,
        bgDisabled: ToneTokens.Colors.bgDisabled,
        bgMuted: ToneTokens.Colors.bgMuted,
        scrim: ToneTokens.Colors.scrim,
        ink: ToneTokens.Colors.ink,
        inkSecondary: ToneTokens.Colors.inkSecondary,
        inkMuted: ToneTokens.Colors.inkMuted,
        inkFaint: ToneTokens.Colors.inkFaint,
        inkDisabled: ToneTokens.Colors.inkDisabled,
        primary: ToneTokens.Colors.primary,
        primaryHover: ToneTokens.Colors.primaryHover,
        primaryActive: ToneTokens.Colors.primaryActive,
        inkOnPrimary: ToneTokens.Colors.inkOnPrimary,
        secondary: ToneTokens.Colors.secondary,
        secondaryHover: ToneTokens.Colors.secondaryHover,
        inkOnSecondary: ToneTokens.Colors.inkOnSecondary,
        accent: ToneTokens.Colors.accent,
        accentSolid: ToneTokens.Colors.accentSolid,
        accentHover: ToneTokens.Colors.accentHover,
        accentInk: ToneTokens.Colors.accentInk,
        accentSoft: ToneTokens.Colors.accentSoft,
        accentBorder: ToneTokens.Colors.accentBorder,
        inkOnAccent: ToneTokens.Colors.inkOnAccent,
        border: ToneTokens.Colors.border,
        borderSubtle: ToneTokens.Colors.borderSubtle,
        borderControl: ToneTokens.Colors.borderControl,
        borderHover: ToneTokens.Colors.borderHover,
        borderStrong: ToneTokens.Colors.borderStrong,
        selectionBg: ToneTokens.Colors.selectionBg,
        selectionInk: ToneTokens.Colors.selectionInk,
        controlThumb: ToneTokens.Colors.controlThumb,
        controlTrack: ToneTokens.Colors.controlTrack,
        switchTrack: ToneTokens.Colors.switchTrack,
        success: ToneTokens.Colors.success,
        successSolid: ToneTokens.Colors.successSolid,
        successInk: ToneTokens.Colors.successInk,
        successBorder: ToneTokens.Colors.successBorder,
        successSoft: ToneTokens.Colors.successSoft,
        inkOnSuccess: ToneTokens.Colors.inkOnSuccess,
        warning: ToneTokens.Colors.warning,
        warningSolid: ToneTokens.Colors.warningSolid,
        warningInk: ToneTokens.Colors.warningInk,
        warningBorder: ToneTokens.Colors.warningBorder,
        warningSoft: ToneTokens.Colors.warningSoft,
        inkOnWarning: ToneTokens.Colors.inkOnWarning,
        danger: ToneTokens.Colors.danger,
        dangerSolid: ToneTokens.Colors.dangerSolid,
        dangerInk: ToneTokens.Colors.dangerInk,
        dangerBorder: ToneTokens.Colors.dangerBorder,
        dangerSoft: ToneTokens.Colors.dangerSoft,
        inkOnDanger: ToneTokens.Colors.inkOnDanger,
        info: ToneTokens.Colors.info,
        infoSolid: ToneTokens.Colors.infoSolid,
        infoInk: ToneTokens.Colors.infoInk,
        infoBorder: ToneTokens.Colors.infoBorder,
        infoSoft: ToneTokens.Colors.infoSoft,
        inkOnInfo: ToneTokens.Colors.inkOnInfo,
        ai: ToneTokens.Colors.ai,
        aiSolid: ToneTokens.Colors.aiSolid,
        aiInk: ToneTokens.Colors.aiInk,
        aiBorder: ToneTokens.Colors.aiBorder,
        aiSoft: ToneTokens.Colors.aiSoft,
        inkOnAi: ToneTokens.Colors.inkOnAi,
        glassMediaBg: ToneTokens.Colors.glassMediaBg,
        glassMediaBorder: ToneTokens.Colors.glassMediaBorder,
        chart1: ToneTokens.Colors.chart1,
        chart2: ToneTokens.Colors.chart2,
        chart3: ToneTokens.Colors.chart3,
        chart4: ToneTokens.Colors.chart4,
        chart5: ToneTokens.Colors.chart5,
        chart6: ToneTokens.Colors.chart6,
        chart7: ToneTokens.Colors.chart7,
        chart8: ToneTokens.Colors.chart8,
        chartSeq1: ToneTokens.Colors.chartSeq1,
        chartSeq2: ToneTokens.Colors.chartSeq2,
        chartSeq3: ToneTokens.Colors.chartSeq3,
        chartSeq4: ToneTokens.Colors.chartSeq4,
        chartSeq5: ToneTokens.Colors.chartSeq5,
        chartDivNeg: ToneTokens.Colors.chartDivNeg,
        chartDivMid: ToneTokens.Colors.chartDivMid,
        chartDivPos: ToneTokens.Colors.chartDivPos
    )
}

/// Root Tone UI v1.3 theme value injected via SwiftUI `@Environment(\.toneTheme)`.
public struct ToneTheme: Sendable, Hashable {
    public static let `default` = ToneTheme()

    public let colors: ToneColorPalette
    public let brandOverride: ToneBrandOverride?

    public init(brandOverride: ToneBrandOverride? = nil) {
        self.brandOverride = brandOverride
        if let brandOverride {
            self.colors = brandOverride.applySafely(to: .default)
        } else {
            self.colors = .default
        }
    }

    public func applying(_ brandOverride: ToneBrandOverride?) -> ToneTheme {
        ToneTheme(brandOverride: brandOverride)
    }

    public func color(_ token: KeyPath<ToneColorPalette, ToneAdaptiveColor>, for colorScheme: ColorScheme) -> Color {
        colors[keyPath: token].color(for: colorScheme)
    }
}

extension EnvironmentValues {
    @Entry public var toneTheme: ToneTheme = .default
}

public extension View {
    /// Applies a `ToneTheme` (and optional enterprise `ToneBrandOverride`) to the subtree.
    func toneTheme(_ theme: ToneTheme) -> some View {
        environment(\.toneTheme, theme)
    }
}
