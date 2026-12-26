import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 120Hz ProMotion streaming AI conversation view with `O(1)/token` incremental
/// Markdown rendering, smart scroll lock (`ScrollPosition`), collapsible L2 thinking/tool trace,
/// flat inline Tone IR rendering (zero Card-in-Card), and offline outbox draft queueing.
public struct ChatRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: ChatViewModel?
    private let onNavigateBack: (() -> Void)?

    public init(
        viewModel: ChatViewModel? = nil,
        onNavigateBack: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        if let viewModel {
            ChatContentView(viewModel: viewModel, onNavigateBack: onNavigateBack)
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "对话")
                Spacer()
                ToneEmptyState(
                    systemImage: "bubble.left.and.bubble.right",
                    title: "选择一个对话开始交流",
                    message: "在指挥中心新建或打开对话后即可查看流式回复。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct ChatContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var viewModel: ChatViewModel
    let onNavigateBack: (() -> Void)?

    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var userDetachedFromBottom: Bool = false

    var body: some View {
        let callbacks = viewModel.makeToneIRCallbacks()
        let mediaLoader: ToneMarkdownView.MediaLoader = { reference in
            await viewModel.loadInlineMarkdownMedia(
                rawSource: reference.source,
                altText: reference.alt
            )
        }

        VStack(spacing: 0) {
            ToneHeaderBar(
                title: viewModel.title,
                leading: {
                    if let onNavigateBack {
                        ToneIconButton(
                            systemImage: "chevron.left",
                            accessibilityLabel: "返回"
                        ) {
                            viewModel.disconnectStream()
                            onNavigateBack()
                        }
                    }
                },
                trailing: {
                    if viewModel.isStreaming {
                        ToneButton(
                            "停止",
                            systemImage: "stop.fill",
                            variant: .secondary
                        ) {
                            Task { await viewModel.stopRun() }
                        }
                    }
                }
            )

            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                        if viewModel.isOffline {
                            ToneInlineBanner(
                                title: "当前处于离线模式",
                                message: viewModel.pendingOfflineDraftCount > 0
                                    ? "已暂存 \(viewModel.pendingOfflineDraftCount) 条待发送消息，恢复连接后可一键重发。"
                                    : "正在展示本地缓存消息，您仍可编写新消息暂存至待发送队列。",
                                tone: .neutral,
                                actionTitle: viewModel.pendingOfflineDraftCount > 0 ? "重试发送" : "重新连接"
                            ) {
                                Task {
                                    await viewModel.loadMessages()
                                    await viewModel.flushPendingOutboxDrafts()
                                }
                            }
                        }

                        if let error = viewModel.error {
                            ToneHumanErrorView(error: error) {
                                viewModel.clearError()
                                Task { await viewModel.loadMessages() }
                            }
                        }

                        ToneIRActionFeedbackBanner(
                            isExecuting: viewModel.toneIRActionSession.isExecuting,
                            outcome: viewModel.toneIRActionSession.outcome,
                            exportedPayload: viewModel.toneIRActionSession.exportedPayload,
                            onOpenApproval: { approvalID in
                                viewModel.openApprovalDetail(approvalID)
                            },
                            onDismiss: {
                                viewModel.toneIRActionSession.clearOutcome()
                            }
                        )

                        if viewModel.isChatPluginUnavailable {
                            ToneEmptyState(
                                systemImage: "bubble.left.and.bubble.right",
                                title: "协作频道暂未启用",
                                message: "当前工作区尚未安装协作频道插件，请使用审批、空间与工作区视图，或联系管理员启用。"
                            )
                        } else if viewModel.isLoading && viewModel.messages.isEmpty && viewModel.streamingTurn == nil {
                            HStack(spacing: ToneTokens.Spacing.space2) {
                                ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                                Text("正在加载对话记录…")
                                    .toneFont(.sm, weight: .regular)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            }
                            .padding(.vertical, ToneTokens.Spacing.space6)
                            .frame(maxWidth: .infinity)
                        } else if viewModel.messages.isEmpty && viewModel.streamingTurn == nil {
                            ToneEmptyState(
                                systemImage: "text.bubble",
                                title: "开始新对话",
                                message: "在下方输入您的问题，工作区助手将为您查阅资料并回复。"
                            )
                        } else {
                            ForEach(viewModel.messages) { item in
                                ChatMessageBubbleView(
                                    item: item,
                                    callbacks: callbacks,
                                    onLoadMedia: mediaLoader,
                                    onRetryOfflineDraft: {
                                        Task { await viewModel.flushPendingOutboxDrafts() }
                                    },
                                    onCancelOfflineDraft: { key in
                                        Task { await viewModel.cancelOfflineDraft(idempotencyKey: key) }
                                    }
                                )
                                .id(item.id)
                            }

                            if let activeTurn = viewModel.streamingTurn {
                                ActiveStreamingTurnBubbleView(
                                    buffer: activeTurn,
                                    callbacks: callbacks,
                                    onLoadMedia: mediaLoader
                                )
                                .id(activeTurn.turnUUID)
                            }
                        }
                    }
                    .padding(.horizontal, ToneTokens.Spacing.space4)
                    .padding(.vertical, ToneTokens.Spacing.space4)
                }
                .defaultScrollAnchor(.bottom)
                .scrollPosition($scrollPosition)
                .scrollDismissesKeyboard(.interactively)
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let maxOffsetY = max(
                        0,
                        geo.contentSize.height + geo.contentInsets.bottom - geo.containerSize.height
                    )
                    return (maxOffsetY - geo.contentOffset.y) > 72
                } action: { _, isDetached in
                    if userDetachedFromBottom != isDetached {
                        userDetachedFromBottom = isDetached
                    }
                }
                .onChange(of: viewModel.messages.count) { _, _ in
                    if !userDetachedFromBottom {
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                }
                .onChange(of: viewModel.streamingTurn?.coalescedFlushCount ?? 0) { _, _ in
                    if !userDetachedFromBottom {
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                }

                if userDetachedFromBottom && (!viewModel.messages.isEmpty || viewModel.streamingTurn != nil) {
                    jumpToBottomPill
                        .padding(.bottom, ToneTokens.Spacing.space3)
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
        .toneIROntologyRuntime(viewModel.ontologyRuntime)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !viewModel.isChatPluginUnavailable {
                composerBar
            }
        }
        .task {
            if viewModel.messages.isEmpty && !viewModel.isLoading {
                await viewModel.loadMessages()
            }
        }
        .onDisappear {
            viewModel.disconnectStream()
        }
    }

    private var jumpToBottomPill: some View {
        let shadowSpec = ToneTokens.Elevation.sm
        let shadowAlpha = colorScheme == .dark ? shadowSpec.darkShadowAlpha : shadowSpec.lightShadowAlpha
        return Button {
            userDetachedFromBottom = false
            ToneMotion.withToneAnimation(.fluid, reduceMotion: reduceMotion) {
                scrollPosition.scrollTo(edge: .bottom)
            }
        } label: {
            HStack(spacing: ToneTokens.Spacing.space1_5) {
                Image(systemName: "arrow.down")
                    .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .semibold))
                Text(viewModel.isStreaming ? "回到最新回复" : "回到最新")
                    .toneFont(.xs, weight: .semibold)
            }
            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
            .padding(.horizontal, ToneTokens.Spacing.space4)
            .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)
            .background(theme.colors.bgElevated.color(for: colorScheme))
            .toneClipped(.pill)
            .toneBorder(
                theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
                radius: ToneTokens.Radii.pill,
                lineWidth: 1.0
            )
            .shadow(
                color: theme.colors.ink.color(for: colorScheme).opacity(shadowAlpha),
                radius: shadowSpec.blurRadius,
                x: 0,
                y: shadowSpec.offsetY
            )
        }
        .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleButton))
        .accessibilityLabel("滚动到最新消息")
        .accessibilityIdentifier("chat_jump_to_bottom_btn")
    }

    private var composerBar: some View {
        let canSend = !viewModel.composerInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !viewModel.isSending
            && !viewModel.sessionRevoked

        return VStack(spacing: 0) {
            Rectangle()
                .fill(theme.colors.borderColor(subtle: true, for: colorScheme, contrast: colorSchemeContrast))
                .frame(height: 0.5)

            HStack(alignment: .bottom, spacing: ToneTokens.Spacing.space2) {
                TextField(
                    viewModel.isOffline ? "离线输入消息（将暂存待发）…" : "输入消息…",
                    text: $viewModel.composerInput,
                    axis: .vertical
                )
                .toneInputFont()
                .lineLimit(1...5)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                .padding(.horizontal, ToneTokens.Spacing.space3)
                .padding(.vertical, ToneTokens.Spacing.space2)
                .frame(minHeight: ToneTokens.TouchTargets.iosMinPt, alignment: .center)
                .background(theme.colors.bgInput.color(for: colorScheme))
                .toneClipped(.md)
                .toneBorder(
                    theme.colors.controlBorderColor(hasError: false, for: colorScheme, contrast: colorSchemeContrast),
                    radius: ToneTokens.Radii.md,
                    lineWidth: 1.0
                )
                .disabled(viewModel.sessionRevoked)
                .accessibilityLabel("输入消息")
                .accessibilityIdentifier("chat_input")

                if viewModel.isStreaming {
                    ToneButton(
                        "停止",
                        variant: .secondary,
                        accessibilityIdentifier: "chat_stop_btn"
                    ) {
                        Task { await viewModel.stopRun() }
                    }
                } else {
                    ToneButton(
                        viewModel.isOffline ? "暂存" : "发送",
                        variant: .primary,
                        isLoading: viewModel.isSending,
                        isDisabled: !canSend,
                        accessibilityIdentifier: "chat_send_btn"
                    ) {
                        userDetachedFromBottom = false
                        Task { await viewModel.sendMessage() }
                    }
                    .keyboardShortcut(.return, modifiers: [.command])
                }
            }
            .padding(.horizontal, ToneTokens.Spacing.space4)
            .padding(.vertical, ToneTokens.Spacing.space3)
            .background(theme.colors.bgSurface.color(for: colorScheme))
        }
    }
}

/// Isolated streaming bubble observing ONLY `StreamingTurnBuffer` so 120Hz flushes never re-evaluate historical bubbles.
private struct ActiveStreamingTurnBubbleView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let buffer: StreamingTurnBuffer
    let callbacks: ToneIRCallbacks
    let onLoadMedia: ToneMarkdownView.MediaLoader

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                if !buffer.thinking.isEmpty {
                    ChatThinkingDisclosureView(thinking: buffer.thinking, isStreaming: true)
                }

                if !buffer.toolCalls.isEmpty {
                    ChatToolCallsDisclosureView(calls: buffer.toolCalls)
                }

                if !buffer.content.isEmpty {
                    ToneMarkdownView(
                        blocks: buffer.markdownAccumulator.blocks,
                        onLoadMedia: onLoadMedia
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        ToneSpinner(size: ToneTokens.TouchTargets.iconSm)
                        Text(buffer.thinking.isEmpty ? "正在生成回复…" : "正在深入思考…")
                            .toneFont(.sm, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    }
                }

                if let validated = buffer.validatedToneIR {
                    ToneIRDocumentView(
                        validatedDocument: validated,
                        callbacks: callbacks,
                        surfaceStyle: .flat
                    )
                    .toneIRDemotePrimaryActions()
                } else if let doc = buffer.inlineToneIR {
                    ToneIRDocumentView(
                        document: doc,
                        callbacks: callbacks,
                        surfaceStyle: .flat
                    )
                    .toneIRDemotePrimaryActions()
                }
            }
            .padding(ToneTokens.Spacing.space4)
            .background(theme.colors.bgCard.color(for: colorScheme))
            .toneClipped(.lg)
            .toneBorder(
                theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
                radius: ToneTokens.Radii.lg,
                lineWidth: 1.0
            )

            Spacer(minLength: ToneTokens.Spacing.space4)
        }
    }
}

private struct ChatMessageBubbleView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let item: ChatMessageUIItem
    let callbacks: ToneIRCallbacks
    let onLoadMedia: ToneMarkdownView.MediaLoader?
    let onRetryOfflineDraft: (() -> Void)?
    let onCancelOfflineDraft: ((String) -> Void)?

    var body: some View {
        let isUser = item.message.role == .user

        VStack(alignment: isUser ? .trailing : .leading, spacing: ToneTokens.Spacing.space1_5) {
            HStack {
                if isUser {
                    Spacer(minLength: ToneTokens.Spacing.space8)
                }

                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    if !isUser, let thinking = item.message.thinking, !thinking.isEmpty {
                        ChatThinkingDisclosureView(thinking: thinking, isStreaming: item.message.isStreaming)
                    }

                    if !isUser && !item.message.toolCalls.isEmpty {
                        ChatToolCallsDisclosureView(calls: item.message.toolCalls)
                    }

                    if !item.message.content.isEmpty {
                        if isUser {
                            Text(item.message.content)
                                .toneFont(.base, weight: .regular)
                                .foregroundStyle(theme.colors.inkOnPrimary.color(for: colorScheme))
                                .textSelection(.enabled)
                        } else {
                            ToneMarkdownView(
                                blocks: item.markdownBlocks,
                                onLoadMedia: onLoadMedia
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if item.message.isStreaming {
                        HStack(spacing: ToneTokens.Spacing.space2) {
                            ToneSpinner(size: ToneTokens.TouchTargets.iconSm)
                            Text("正在生成回复…")
                                .toneFont(.sm, weight: .regular)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        }
                    }

                    if let validated = item.validatedToneIR {
                        ToneIRDocumentView(
                            validatedDocument: validated,
                            callbacks: callbacks,
                            surfaceStyle: .flat
                        )
                        .toneIRDemotePrimaryActions()
                    } else if let doc = item.inlineToneIR {
                        ToneIRDocumentView(
                            document: doc,
                            callbacks: callbacks,
                            surfaceStyle: .flat
                        )
                        .toneIRDemotePrimaryActions()
                    }
                }
                .padding(ToneTokens.Spacing.space4)
                .background(
                    isUser
                        ? theme.colors.primary.color(for: colorScheme)
                        : theme.colors.bgCard.color(for: colorScheme)
                )
                .toneClipped(.lg)
                .toneBorder(
                    isUser ? .clear : theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
                    radius: ToneTokens.Radii.lg,
                    lineWidth: isUser ? 0.0 : 1.0
                )

                if !isUser {
                    Spacer(minLength: ToneTokens.Spacing.space4)
                }
            }

            if isUser && item.isPendingOfflineOutbox {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ToneBadge("待联网发送", tone: .warning)

                    if let onRetryOfflineDraft {
                        ToneButton("重试", variant: .ghost, action: onRetryOfflineDraft)
                    }

                    if let key = item.outboxIdempotencyKey, let onCancelOfflineDraft {
                        ToneButton("撤回", variant: .ghost) {
                            onCancelOfflineDraft(key)
                        }
                    }
                }
            }
        }
    }
}

private struct ChatThinkingDisclosureView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let thinking: String
    let isStreaming: Bool

    var body: some View {
        ToneL2Disclosure(
            title: isStreaming ? "思考过程（生成中）" : "查看思考过程",
            copyPayload: thinking,
            copyLabel: "复制思考过程"
        ) {
            Text(thinking)
                .toneFont(.caption, weight: .regular)
                .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ChatToolCallsDisclosureView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let calls: [ChatToolCall]

    var body: some View {
        let summary = ChatViewModel.toolCallsSummaryText(for: calls)
        let tracePayload = calls.map { call in
            // l2-diagnostic
            "\(call.toolName) [\(call.status.rawValue)] \(call.humanSummary)"
        }.joined(separator: "\n")

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            HStack(spacing: ToneTokens.Spacing.space2) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    .accessibilityHidden(true)

                Text(summary)
                    .toneFont(.xs, weight: .medium, monospacedDigits: true)
                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
            }

            ToneL2Disclosure(title: "查看过程记录", copyPayload: tracePayload) {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                    ForEach(calls) { call in
                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                            HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                                Text(call.humanSummary)
                                    .toneFont(.xs, weight: .semibold)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: ToneTokens.Spacing.space2)
                                if let duration = call.durationMs {
                                    // l2-diagnostic
                                    Text("\(duration) ms")
                                        .toneFont(.code, weight: .regular, monospacedDigits: true)
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                        .fixedSize()
                                }
                            }
                            Text(call.toolName)
                                .toneFont(.code, weight: .regular)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            if let output = call.outputPreview, !output.isEmpty {
                                Text(output)
                                    .toneFont(.xs, weight: .regular)
                                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                    .lineLimit(3)
                            }
                        }
                    }
                }
            }
        }
    }
}

#if DEBUG
#Preview("Chat · Light") {
    ChatRootView()
        .toneTheme(ToneTheme())
        .preferredColorScheme(.light)
}

#Preview("Chat · Dark") {
    ChatRootView()
        .toneTheme(ToneTheme())
        .preferredColorScheme(.dark)
}
#endif
