import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Restrained inline notice banner: solid neutral `bgSubtle` paper + `1pt` semantic border.
/// Strictly zero pink/yellow background washes and zero thick left color bars (`P0-05`).
public struct ToneInlineBanner: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let title: String
    private let message: String?
    private let tone: ToneSemanticTone
    private let actionTitle: String?
    private let action: (() -> Void)?

    public init(
        title: String,
        message: String? = nil,
        tone: ToneSemanticTone = .info,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.tone = tone
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        HStack(alignment: .top, spacing: ToneTokens.Spacing.space3) {
            Image(systemName: iconName)
                .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .medium))
                .foregroundStyle(accentInkColor)
                .padding(.top, ToneTokens.Spacing.space0_5)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                Text(title)
                    .toneFont(.sm, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                if let message, !message.isEmpty {
                    Text(message)
                        .toneFont(.caption, weight: .regular)
                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                }

                if let actionTitle, let action {
                    ToneButton(actionTitle, variant: .secondary, action: action)
                        .padding(.top, ToneTokens.Spacing.space1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(ToneTokens.Spacing.space4)
        .background(theme.colors.bgSubtle.color(for: colorScheme))
        .toneClipped(.md)
        .toneBorder(semanticBorderColor, radius: ToneTokens.Radii.md, lineWidth: 1.0)
    }

    private var iconName: String {
        switch tone {
        case .neutral:
            return "info.circle"
        case .success:
            return "checkmark.circle"
        case .warning:
            return "exclamationmark.triangle"
        case .danger:
            return "exclamationmark.octagon"
        case .info:
            return "info.circle"
        case .ai:
            return "sparkles"
        }
    }

    private var accentInkColor: Color {
        switch tone {
        case .neutral:
            return theme.colors.inkSecondary.color(for: colorScheme)
        case .success:
            return theme.colors.successInk.color(for: colorScheme)
        case .warning:
            return theme.colors.warningInk.color(for: colorScheme)
        case .danger:
            return theme.colors.dangerInk.color(for: colorScheme)
        case .info:
            return theme.colors.infoInk.color(for: colorScheme)
        case .ai:
            return theme.colors.aiInk.color(for: colorScheme)
        }
    }

    private var semanticBorderColor: Color {
        switch tone {
        case .neutral:
            return theme.colors.border.color(for: colorScheme)
        case .success:
            return theme.colors.successBorder.color(for: colorScheme)
        case .warning:
            return theme.colors.warningBorder.color(for: colorScheme)
        case .danger:
            return theme.colors.dangerBorder.color(for: colorScheme)
        case .info:
            return theme.colors.infoBorder.color(for: colorScheme)
        case .ai:
            return theme.colors.aiBorder.color(for: colorScheme)
        }
    }
}

/// Calm empty-state view with concise explanation and optional single recovery action.
public struct ToneEmptyState: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let systemImage: String
    private let title: String
    private let message: String?
    private let actionTitle: String?
    private let action: (() -> Void)?

    public init(
        systemImage: String = "tray",
        title: String,
        message: String? = nil,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: ToneTokens.Spacing.space3) {
            Image(systemName: systemImage)
                .font(.system(size: ToneTokens.TouchTargets.iconXl, weight: .regular))
                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                .accessibilityHidden(true)

            Text(title)
                .toneFont(.base, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                .multilineTextAlignment(.center)

            if let message, !message.isEmpty {
                Text(message)
                    .toneFont(.caption, weight: .regular)
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    .multilineTextAlignment(.center)
            }

            if let actionTitle, let action {
                ToneButton(actionTitle, variant: .secondary, action: action)
                    .padding(.top, ToneTokens.Spacing.space1)
            }
        }
        .padding(ToneTokens.Spacing.space6)
        .frame(maxWidth: .infinity)
    }
}

/// Expandable L2 engineering disclosure drawer keeping technical diagnostics, fingerprints,
/// and advanced controls out of calm L0 surfaces (`P0-03`).
public struct ToneL2Disclosure<Content: View>: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let title: String
    private let copyPayload: String?
    private let copyLabel: String
    private let content: Content

    @State private var isExpanded: Bool
    @State private var didCopy: Bool = false

    public init(
        title: String,
        initiallyExpanded: Bool = false,
        copyPayload: String? = nil,
        copyLabel: String = "复制详情",
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self._isExpanded = State(initialValue: initiallyExpanded)
        self.copyPayload = copyPayload
        self.copyLabel = copyLabel
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                ToneMotion.withToneAnimation(.fluid, reduceMotion: reduceMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    Text(title)
                        .toneFont(.sm, weight: .medium)
                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                    Spacer(minLength: ToneTokens.Spacing.space2)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
                .padding(.horizontal, ToneTokens.Spacing.space3)
                .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)

            if isExpanded {
                ToneDivider(subtle: true)

                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    content

                    if let copyPayload, !copyPayload.isEmpty {
                        ToneButton(
                            didCopy ? "已复制" : copyLabel,
                            systemImage: didCopy ? "checkmark" : "doc.on.doc",
                            variant: .secondary
                        ) {
                            copyToClipboard(copyPayload)
                            didCopy = true
                        }
                    }
                }
                .padding(ToneTokens.Spacing.space3)
            }
        }
        .background(theme.colors.bgSubtle.color(for: colorScheme))
        .toneClipped(.md)
        .toneBorder(theme.colors.border.color(for: colorScheme), radius: ToneTokens.Radii.md, lineWidth: 1.0)
    }

    private func copyToClipboard(_ value: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = value
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
    }
}

/// Pure visual field-level error item for `ToneErrorUiModel` (keeps `ToneUI` independent of `FDBCore`).
public struct ToneFieldErrorItem: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let field: String
    public let label: String
    public let message: String

    public init(field: String, label: String, message: String) {
        self.id = "\(field):\(message)"
        self.field = field
        self.label = label
        self.message = message
    }
}

/// Calm L0 error display model consumed by `ToneErrorView`.
public struct ToneErrorUiModel: Sendable, Equatable, Hashable {
    public let title: String
    public let message: String
    public let actionLabel: String?
    public let diagnostic: String?
    public let fieldErrors: [ToneFieldErrorItem]

    public init(
        title: String,
        message: String,
        actionLabel: String? = nil,
        diagnostic: String? = nil,
        fieldErrors: [ToneFieldErrorItem] = []
    ) {
        self.title = title
        self.message = message
        self.actionLabel = actionLabel
        self.diagnostic = diagnostic
        self.fieldErrors = fieldErrors
    }
}

/// Calm L0 error card with optional recovery button and collapsible L2 diagnostic drawer (`P1-10`).
public struct ToneErrorView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let model: ToneErrorUiModel
    private let diagnosticTitle: String
    private let onAction: (() -> Void)?

    public init(
        model: ToneErrorUiModel,
        diagnosticTitle: String = "查看技术详情",
        onAction: (() -> Void)? = nil
    ) {
        self.model = model
        self.diagnosticTitle = diagnosticTitle
        self.onAction = onAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            ToneInlineBanner(
                title: model.title,
                message: model.message,
                tone: .danger,
                actionTitle: onAction == nil ? nil : model.actionLabel,
                action: onAction
            )

            if !model.fieldErrors.isEmpty {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1_5) {
                    ForEach(model.fieldErrors) { item in
                        HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                            Text(item.label)
                                .toneFont(.xs, weight: .semibold)
                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                            Text(item.message)
                                .toneFont(.xs, weight: .regular)
                                .foregroundStyle(theme.colors.dangerInk.color(for: colorScheme))
                        }
                    }
                }
                .padding(.horizontal, ToneTokens.Spacing.space1)
            }

            if let diagnostic = model.diagnostic,
               !diagnostic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ToneL2Disclosure(title: diagnosticTitle, copyPayload: diagnostic) {
                    Text(diagnostic)
                        .toneFont(.code, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// Solid-first elevated sheet container with `36×4pt` drag handle (`bgElevated`, `P0-04`).
public struct ToneSheet<Content: View>: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let title: String?
    private let onClose: (() -> Void)?
    private let content: Content

    public init(
        title: String? = nil,
        onClose: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.onClose = onClose
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            HStack {
                Spacer()
                Capsule(style: .continuous)
                    .fill(theme.colors.borderStrong.color(for: colorScheme))
                    .frame(
                        width: ToneTokens.TouchTargets.sheetHandleWidth,
                        height: ToneTokens.TouchTargets.sheetHandleHeight
                    )
                    .accessibilityHidden(true)
                Spacer()
            }
            .padding(.top, ToneTokens.Spacing.space2)

            if title != nil || onClose != nil {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    if let title {
                        Text(title)
                            .toneFont(.lg, weight: .semibold)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    }
                    Spacer()
                    if let onClose {
                        ToneIconButton(
                            systemImage: "xmark",
                            accessibilityLabel: "关闭",
                            action: onClose
                        )
                    }
                }
            }

            content
        }
        .padding(.horizontal, ToneTokens.Spacing.space5)
        .padding(.bottom, ToneTokens.Spacing.space5)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.colors.bgElevated.color(for: colorScheme))
        .toneClipped(.xl)
        .presentationBackground(theme.colors.bgElevated.color(for: colorScheme))
    }
}

/// Calm loading indicator respecting `accessibilityReduceMotion` without `.repeatForever(`.
public struct ToneSpinner: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let tint: Color?
    private let size: CGFloat

    public init(tint: Color? = nil, size: CGFloat = ToneTokens.TouchTargets.iconLg) {
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        let strokeColor = tint ?? theme.colors.inkMuted.color(for: colorScheme)
        let trackColor = strokeColor.opacity(0.22)

        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let angleDegrees = reduceMotion
                ? 0.0
                : (elapsed * 360.0).truncatingRemainder(dividingBy: 360.0)

            ZStack {
                Circle()
                    .stroke(trackColor, lineWidth: ToneTokens.TouchTargets.iconStrokePtDp)

                Circle()
                    .trim(from: 0.0, to: 0.28)
                    .stroke(
                        strokeColor,
                        style: StrokeStyle(
                            lineWidth: ToneTokens.TouchTargets.iconStrokePtDp,
                            lineCap: .round
                        )
                    )
                    .rotationEffect(.degrees(angleDegrees))
            }
            .frame(width: size, height: size)
        }
        .accessibilityLabel("加载中")
    }
}
