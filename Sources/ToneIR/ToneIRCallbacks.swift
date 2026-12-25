import FDBCore
import SwiftUI
import ToneUI

/// Action callbacks dispatched by interactive L1 Tone IR blocks.
public struct ToneIRCallbacks: Sendable {
    public let onAction: @Sendable (_ actionURI: String, _ params: [String: String]) -> Void
    public let onApprove: @Sendable (_ blockID: String, _ actionURI: String?, _ note: String?) -> Void
    public let onReject: @Sendable (_ blockID: String, _ actionURI: String?, _ note: String?) -> Void
    public let onExport: @Sendable (_ blockID: String, _ format: String, _ paperSize: String) -> Void
    public let onFormSubmit: @Sendable (_ blockID: String, _ actionURI: String?, _ values: [String: String]) -> Void
    public let onFilterChange: @Sendable (_ blockID: String, _ activeFilters: [String: String]) -> Void
    public let onOpenDeepLink: @Sendable (_ uri: String) -> Void
    public let onOpenExternalURL: @Sendable (_ url: String) -> Void

    public init(
        onAction: @escaping @Sendable (_ actionURI: String, _ params: [String: String]) -> Void = { _, _ in },
        onApprove: @escaping @Sendable (_ blockID: String, _ actionURI: String?, _ note: String?) -> Void = { _, _, _ in },
        onReject: @escaping @Sendable (_ blockID: String, _ actionURI: String?, _ note: String?) -> Void = { _, _, _ in },
        onExport: @escaping @Sendable (_ blockID: String, _ format: String, _ paperSize: String) -> Void = { _, _, _ in },
        onFormSubmit: @escaping @Sendable (_ blockID: String, _ actionURI: String?, _ values: [String: String]) -> Void = { _, _, _ in },
        onFilterChange: @escaping @Sendable (_ blockID: String, _ activeFilters: [String: String]) -> Void = { _, _ in },
        onOpenDeepLink: @escaping @Sendable (_ uri: String) -> Void = { _ in },
        onOpenExternalURL: @escaping @Sendable (_ url: String) -> Void = { _ in }
    ) {
        self.onAction = onAction
        self.onApprove = onApprove
        self.onReject = onReject
        self.onExport = onExport
        self.onFormSubmit = onFormSubmit
        self.onFilterChange = onFilterChange
        self.onOpenDeepLink = onOpenDeepLink
        self.onOpenExternalURL = onOpenExternalURL
    }
}

/// Bridges `FDBCore.BrandPalette` into `ToneUI.ToneBrandOverride` while keeping `ToneUI`
/// 100% free of `FDBCore` imports.
public extension BrandPalette {
    func toToneBrandOverride() -> ToneBrandOverride {
        ToneBrandOverride(
            canvasLight: canvasLight,
            canvasDark: canvasDark,
            surfaceLight: surfaceLight,
            surfaceDark: surfaceDark,
            borderLight: borderLight,
            borderDark: borderDark,
            accentColor: accentColor,
            accentColorDark: accentColorDark,
            inkMutedLight: inkMutedLight,
            inkMutedDark: inkMutedDark
        )
    }
}

/// Bridges `FDBCore.HumanError` into `ToneUI.ToneErrorUiModel`.
public extension HumanError {
    func toToneErrorUiModel(locale: ErrorLocale = .zh) -> ToneErrorUiModel {
        ToneErrorUiModel(
            title: title,
            message: message,
            actionLabel: Self.recoveryLabel(for: recoveryAction, locale: locale),
            diagnostic: diagnostic,
            fieldErrors: fieldErrors.map {
                ToneFieldErrorItem(field: $0.field, label: $0.label, message: $0.message)
            }
        )
    }

    private static func recoveryLabel(for action: ErrorRecoveryAction, locale: ErrorLocale) -> String {
        switch action {
        case .retry:
            return locale == .zh ? "重新加载" : "Try again"
        case .signInAgain:
            return locale == .zh ? "重新登录" : "Sign in again"
        case .checkNetwork:
            return locale == .zh ? "检查网络并重试" : "Retry connection"
        case .trustCertificate:
            return locale == .zh ? "核对证书" : "Review certificate"
        case .upgradeApp:
            return locale == .zh ? "前往更新" : "Update app"
        case .contactAdmin:
            return locale == .zh ? "联系管理员" : "Contact admin"
        case .fixInput:
            return locale == .zh ? "返回修改" : "Review input"
        case .dismiss:
            return locale == .zh ? "知道了" : "Dismiss"
        }
    }
}

/// Convenience wrapper rendering a `FDBCore.HumanError` using `ToneUI.ToneErrorView`.
public struct ToneHumanErrorView: View {
    private let error: HumanError
    private let locale: ErrorLocale
    private let onAction: (() -> Void)?

    public init(
        error: HumanError,
        locale: ErrorLocale = .zh,
        onAction: (() -> Void)? = nil
    ) {
        self.error = error
        self.locale = locale
        self.onAction = onAction
    }

    public var body: some View {
        ToneErrorView(
            model: error.toToneErrorUiModel(locale: locale),
            diagnosticTitle: locale == .zh ? "查看技术详情" : "Technical details",
            onAction: onAction
        )
    }
}
