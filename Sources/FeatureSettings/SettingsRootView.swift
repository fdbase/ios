import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 settings view hosting workspace switching, Light/Dark/System theme picker,
/// active sessions management, clean logout, and collapsible L2 diagnostics.
public struct SettingsRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: SettingsViewModel?

    public init(viewModel: SettingsViewModel? = nil) {
        self.viewModel = viewModel
    }

    public var body: some View {
        if let viewModel {
            SettingsContentView(viewModel: viewModel)
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "设置")
                Spacer()
                ToneEmptyState(
                    systemImage: "slider.horizontal.3",
                    title: "设置已就绪",
                    message: "连接工作区后可管理外观、登录设备与账号安全。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct SettingsContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        VStack(spacing: 0) {
            ToneHeaderBar(title: "设置")

            if let feedback = viewModel.feedbackMessage {
                ToneInlineBanner(
                    title: feedback,
                    tone: .success,
                    actionTitle: "知道了"
                ) {
                    viewModel.clearFeedback()
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space3)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.sectionGap) {
                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            viewModel.clearError()
                        }
                    }

                    workspaceSection
                    appearanceSection
                    sessionsSection
                    diagnosticsSection
                    logoutSection
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.vertical, ToneTokens.Spacing.space5)
            }
            .refreshable {
                await viewModel.load()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
        .task {
            if viewModel.activeServer == nil && !viewModel.isLoadingSessions {
                await viewModel.load()
            }
        }
    }

    private var workspaceSection: some View {
        ToneCard {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                Text("当前工作区")
                    .toneFont(.lg, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                if let active = viewModel.activeServer {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                            Text(active.name)
                                .toneFont(.base, weight: .semibold)
                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                            Text(active.baseURL)
                                .toneFont(.xs, weight: .regular)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                .lineLimit(1)
                        }
                        Spacer()
                        ToneBadge("当前", tone: .neutral)
                    }
                }

                let otherServers = viewModel.servers.filter { $0.id != viewModel.activeServer?.id }
                if !otherServers.isEmpty {
                    ToneDivider(subtle: true)
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                        Text("切换其他工作区")
                            .toneFont(.xs, weight: .medium)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))

                        ForEach(otherServers) { server in
                            Button {
                                Task { await viewModel.switchServer(server.id) }
                            } label: {
                                HStack {
                                    Text(server.name)
                                        .toneFont(.sm, weight: .medium)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    Spacer()
                                    Image(systemName: "arrow.right.circle")
                                        .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .regular))
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                }
                                .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                ToneButton(
                    "添加工作区",
                    systemImage: "plus",
                    variant: .secondary,
                    fullWidth: true
                ) {
                    viewModel.requestAddServer()
                }
            }
        }
    }

    private var appearanceSection: some View {
        ToneCard {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                Text("外观主题")
                    .toneFont(.lg, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                HStack(spacing: ToneTokens.Spacing.space2) {
                    themeButton(title: "跟随系统", mode: .system, identifier: "theme_system_btn")
                    themeButton(title: "浅色", mode: .light, identifier: "theme_light_btn")
                    themeButton(title: "深色", mode: .dark, identifier: "theme_dark_btn")
                }
            }
        }
    }

    private func themeButton(title: String, mode: ThemeMode, identifier: String) -> some View {
        let isSelected = viewModel.themeMode == mode
        return Button {
            Task { await viewModel.selectThemeMode(mode) }
        } label: {
            Text(title)
                .toneFont(.sm, weight: isSelected ? .semibold : .medium)
                .foregroundStyle(
                    isSelected
                        ? theme.colors.inkOnPrimary.color(for: colorScheme)
                        : theme.colors.inkSecondary.color(for: colorScheme)
                )
                .frame(maxWidth: .infinity, minHeight: ToneTokens.TouchTargets.iosMinPt)
                .background(
                    isSelected
                        ? theme.colors.primary.color(for: colorScheme)
                        : theme.colors.bgSubtle.color(for: colorScheme)
                )
                .toneClipped(.md)
                .toneBorder(
                    isSelected ? .clear : theme.colors.border.color(for: colorScheme),
                    radius: ToneTokens.Radii.md,
                    lineWidth: isSelected ? 0.0 : 1.0
                )
                .contentShape(ToneShapes.rect(.md))
        }
        .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleButton))
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var sessionsSection: some View {
        ToneCard {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                Text("已登录设备")
                    .toneFont(.lg, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                if viewModel.isLoadingSessions && viewModel.sessions.isEmpty {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        ToneSpinner(size: ToneTokens.TouchTargets.iconSm)
                        Text("正在加载登录设备…")
                            .toneFont(.sm, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    }
                } else if viewModel.sessions.isEmpty {
                    Text("暂无活跃设备记录。")
                        .toneFont(.caption, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                } else {
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                        ForEach(Array(viewModel.sessions.enumerated()), id: \.element.id) { index, session in
                            if index > 0 {
                                ToneDivider(subtle: true)
                            }
                            HStack(alignment: .center, spacing: ToneTokens.Spacing.space3) {
                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                                    Text(session.clientLabel ?? session.clientKind ?? "已登录设备")
                                        .toneFont(.sm, weight: .semibold)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                                    let timeText = HumanFormat.relativeTime(from: session.lastSeenAt ?? session.createdAt)
                                    let subtitle = HumanFormat.joinCalm([session.ipAddr ?? "", timeText])
                                    if !subtitle.isEmpty {
                                        Text(subtitle)
                                            .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                    }
                                }

                                Spacer(minLength: ToneTokens.Spacing.space2)

                                if session.current {
                                    ToneBadge("当前设备", tone: .neutral)
                                } else {
                                    ToneButton("下线", variant: .dangerOutline) {
                                        Task { await viewModel.revokeSession(session.id) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        ToneL2Disclosure(
            title: "诊断与版本信息",
            copyPayload: viewModel.diagnosticSummary,
            copyLabel: "复制诊断信息"
        ) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                diagnosticRow(label: "客户端版本", value: viewModel.appVersion)
                diagnosticRow(label: "服务端版本", value: viewModel.serverVersion.isEmpty ? "—" : viewModel.serverVersion)
                diagnosticRow(label: "协议版本", value: viewModel.apiVersion)

                if !viewModel.diagnosticSummary.isEmpty {
                    ToneDivider(subtle: true)
                    Text(viewModel.diagnosticSummary)
                        .toneFont(.code, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func diagnosticRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .toneFont(.xs, weight: .medium)
                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
            Spacer()
            Text(value)
                .toneFont(.xs, weight: .regular, monospacedDigits: true)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
        }
    }

    private var logoutSection: some View {
        ToneButton(
            "退出当前工作区",
            systemImage: "rectangle.portrait.and.arrow.right",
            variant: .dangerOutline,
            isLoading: viewModel.isLoggingOut,
            fullWidth: true,
            accessibilityIdentifier: "settings_logout_btn"
        ) {
            Task { await viewModel.logout() }
        }
    }
}
