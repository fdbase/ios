import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 personal command hub displaying pending approvals, recent conversations,
/// a single Primary CTA「新建对话」, and L1 Tone IR / `ui-manifest` workspace slots.
public struct HubRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: HubViewModel?

    public init(viewModel: HubViewModel? = nil) {
        self.viewModel = viewModel
    }

    public var body: some View {
        if let viewModel {
            HubContentView(viewModel: viewModel)
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "指挥中心")
                Spacer()
                ToneEmptyState(
                    systemImage: "square.grid.2x2",
                    title: "指挥中心已就绪",
                    message: "连接工作区后将在此聚合审批、对话与工作区动态。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct HubContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: HubViewModel

    var body: some View {
        VStack(spacing: 0) {
            ToneHeaderBar(
                title: viewModel.workspaceName.isEmpty ? "指挥中心" : viewModel.workspaceName,
                subtitle: viewModel.userDisplayName.isEmpty ? nil : viewModel.userDisplayName,
                trailing: {
                    ToneIconButton(
                        systemImage: "arrow.clockwise",
                        accessibilityLabel: "刷新指挥中心",
                        isDisabled: viewModel.isLoading
                    ) {
                        Task { await viewModel.load() }
                    }
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.sectionGap) {
                    if viewModel.isOffline {
                        ToneInlineBanner(
                            title: "当前处于离线模式",
                            message: "正在展示本地缓存内容，恢复连接后可刷新同步最新动态。",
                            tone: .neutral,
                            actionTitle: "重新连接"
                        ) {
                            Task { await viewModel.load() }
                        }
                    }

                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            Task { await viewModel.load() }
                        }
                    }

                    if viewModel.isChatAvailable {
                        // Single Primary CTA in viewport (P0-05)
                        ToneButton(
                            "新建对话",
                            systemImage: "square.and.pencil",
                            variant: .primary,
                            isLoading: viewModel.isCreatingConversation,
                            isDisabled: viewModel.isOffline,
                            fullWidth: true,
                            accessibilityIdentifier: "hub_new_chat_btn"
                        ) {
                            Task { await viewModel.createNewConversation() }
                        }
                    }

                    pendingApprovalsCard

                    if viewModel.isChatAvailable {
                        recentConversationsSection
                    }

                    if !viewModel.nativeWidgets.isEmpty || !viewModel.fallbackCards.isEmpty {
                        workspaceSlotsSection
                    }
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
            if viewModel.conversations.isEmpty && viewModel.spaces.isEmpty && !viewModel.isLoading {
                await viewModel.load()
            }
        }
    }

    private var pendingApprovalsCard: some View {
        Button {
            viewModel.openApprovals()
        } label: {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                        Text("待处理审批")
                            .toneFont(.sm, weight: .medium)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))

                        Text("\(viewModel.pendingApprovalsCount)")
                            .toneFont(.display2xl, weight: .semibold, monospacedDigits: true)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    }

                    Spacer(minLength: ToneTokens.Spacing.space2)

                    if viewModel.pendingApprovalsCount > 0 {
                        ToneBadge("需处理", tone: .warning)
                    } else {
                        ToneBadge("已清空", tone: .neutral)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        }
        .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleCard))
        .accessibilityLabel("待处理审批 \(viewModel.pendingApprovalsCount) 项")
    }

    private var recentConversationsSection: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            Text("最近对话")
                .toneFont(.lg, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

            if viewModel.isLoading && viewModel.conversations.isEmpty {
                ToneCard {
                    HStack(spacing: ToneTokens.Spacing.space3) {
                        ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                        Text("正在同步最近对话…")
                            .toneFont(.sm, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    }
                }
            } else if viewModel.conversations.isEmpty {
                ToneCard {
                    ToneEmptyState(
                        systemImage: "bubble.left.and.bubble.right",
                        title: "暂无最近对话",
                        message: "点击上方「新建对话」即可开始向工作区助手提问。"
                    )
                }
            } else {
                ToneCard(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(viewModel.conversations.enumerated()), id: \.element.id) { index, conv in
                            if index > 0 {
                                ToneDivider(subtle: true)
                                    .padding(.leading, ToneTokens.Spacing.space4)
                            }
                            conversationRow(conv)
                        }
                    }
                }
            }
        }
    }

    private func conversationRow(_ conv: ConversationSummary) -> some View {
        Button {
            viewModel.openConversation(conv.id)
        } label: {
            HStack(alignment: .top, spacing: ToneTokens.Spacing.space3) {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                    Text(conv.title.isEmpty ? "未命名对话" : conv.title)
                        .toneFont(.base, weight: .medium)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        .lineLimit(1)

                    if let preview = conv.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .toneFont(.caption, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: ToneTokens.Spacing.space2)

                VStack(alignment: .trailing, spacing: ToneTokens.Spacing.space1_5) {
                    let timeText = HumanFormat.relativeTime(from: conv.updatedAt)
                    if !timeText.isEmpty {
                        Text(timeText)
                            .toneFont(.xs, weight: .regular, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkFaint.color(for: colorScheme))
                    }

                    if conv.unreadCount > 0 {
                        ToneBadge(conv.unreadCount > 99 ? "99+" : "\(conv.unreadCount)", tone: .info)
                    }
                }
            }
            .padding(.horizontal, ToneTokens.Spacing.space4)
            .padding(.vertical, ToneTokens.Spacing.space3)
            .frame(minHeight: ToneTokens.TouchTargets.iosMinPt, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var workspaceSlotsSection: some View {
        let callbacks = ToneIRCallbacks(
            onOpenDeepLink: { uri in
                Task { @MainActor in
                    viewModel.openDeepLink(uri)
                }
            },
            onOpenExternalURL: { url in
                Task { @MainActor in
                    viewModel.openExternalURL(url)
                }
            }
        )

        return VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
            Text("工作区视图")
                .toneFont(.lg, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

            ForEach(viewModel.nativeWidgets) { widget in
                ToneIRDocumentView(document: widget.document, callbacks: callbacks)
            }

            ForEach(viewModel.fallbackCards) { item in
                UIManifestFallbackCard(
                    slot: item.slot,
                    fallback: item.fallback,
                    safeEntryURL: item.safeEntryURL,
                    onOpenInBrowser: item.safeEntryURL == nil ? nil : { url in
                        viewModel.openExternalURL(url)
                    }
                )
            }
        }
    }
}
