import SwiftUI

/// Single-source spring presets aligned with `tone.mjs spring` (`docs/TONE_UI_MOBILE_SPEC.md` §2.5).
public enum ToneSpringKind: String, Sendable, Hashable, CaseIterable {
    case snappy
    case pressRelease
    case fluid
    case tactile
    case gentle

    public var preset: ToneSpringPreset {
        switch self {
        case .snappy:
            return ToneTokens.Motion.snappy
        case .pressRelease:
            return ToneTokens.Motion.pressRelease
        case .fluid:
            return ToneTokens.Motion.fluid
        case .tactile:
            return ToneTokens.Motion.tactile
        case .gentle:
            return ToneTokens.Motion.gentle
        }
    }
}

/// Calm, interruptible physics motion wrappers with mandatory `accessibilityReduceMotion` guard.
public enum ToneMotion: Sendable {
    public static let pressScaleButton: CGFloat = 0.98
    public static let pressScaleIcon: CGFloat = 0.95
    public static let pressScaleCard: CGFloat = 0.99

    public static func preset(for kind: ToneSpringKind) -> ToneSpringPreset {
        kind.preset
    }

    /// Returns `nil` (instant transition) when Reduce Motion is enabled, or the exact
    /// Tone UI single-source spring animation otherwise.
    public static func animation(_ kind: ToneSpringKind, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        let p = kind.preset
        return .spring(response: p.response, dampingFraction: p.dampingFraction)
    }

    /// Executes a state change with the requested Tone spring, collapsing to an instant
    /// update when Reduce Motion is active.
    public static func withToneAnimation<Result>(
        _ kind: ToneSpringKind,
        reduceMotion: Bool,
        _ body: () throws -> Result
    ) rethrows -> Result {
        if let anim = animation(kind, reduceMotion: reduceMotion) {
            return try withAnimation(anim, body)
        }
        return try body()
    }
}
