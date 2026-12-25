import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 streaming AI conversation view with L0 tool-call aggregation,
/// collapsible L2 execution trace, inline Tone IR rendering, and `.safeAreaInset` composer.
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

    @Bindable var viewModel: ChatViewModel
    let onNavigateBack: (() -> Void)?

    var body: some View {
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

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                        if viewModel.isOffline {
                            ToneInlineBanner(
                                title: "当前处于离线模式",
                                message: "正在展示本地缓存的历史消息，恢复连接后可继续对话。",
                                tone: .neutral
                            )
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
                        } else if viewModel.isLoading && viewModel.messages.isEmpty {
                            HStack(spacing: ToneTokens.Spacing.space2) {
                                ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                                Text("正在加载对话记录…")
                                    .toneFont(.sm, weight: .regular)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            }
                            .padding(.vertical, ToneTokens.Spacing.space6)
                            .frame(maxWidth: .infinity)
                        } else if viewModel.messages.isEmpty {
                            ToneEmptyState(
                                systemImage: "text.bubble",
                                title: "开始新对话",
                                message: "在下方输入您的问题，工作区助手将为您查阅资料并回复。"
                            )
                        } else {
                            ForEach(viewModel.messages) { item in
                                ChatMessageBubbleView(
                                    item: item,
                                    callbacks: viewModel.makeToneIRCallbacks()
                                )
                                .id(item.id)
                            }
                        }
                    }
                    .padding(.horizontal, ToneTokens.Spacing.space4)
                    .padding(.vertical, ToneTokens.Spacing.space4)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: viewModel.messages.count) { _, _ in
                    if let lastID = viewModel.messages.last?.id {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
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

    private var composerBar: some View {
        let canSend = !viewModel.composerInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !viewModel.isSending
            && !viewModel.sessionRevoked
            && !viewModel.isOffline

        return VStack(spacing: 0) {
            Rectangle()
                .fill(theme.colors.borderSubtle.color(for: colorScheme))
                .frame(height: 0.5)

            HStack(alignment: .bottom, spacing: ToneTokens.Spacing.space2) {
                TextField("输入消息…", text: $viewModel.composerInput, axis: .vertical)
                    .font(ToneTypography.inputFont)
                    .lineLimit(1...5)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    .padding(.horizontal, ToneTokens.Spacing.space3)
                    .padding(.vertical, ToneTokens.Spacing.space2)
                    .frame(minHeight: ToneTokens.TouchTargets.iosMinPt, alignment: .center)
                    .background(theme.colors.bgInput.color(for: colorScheme))
                    .toneClipped(.md)
                    .toneBorder(theme.colors.borderControl.color(for: colorScheme), radius: ToneTokens.Radii.md, lineWidth: 1.0)
                    .disabled(viewModel.sessionRevoked || viewModel.isOffline)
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
                        "发送",
                        variant: .primary,
                        isLoading: viewModel.isSending,
                        isDisabled: !canSend,
                        accessibilityIdentifier: "chat_send_btn"
                    ) {
                        Task { await viewModel.sendMessage() }
                    }
                }
            }
            .padding(.horizontal, ToneTokens.Spacing.space4)
            .padding(.vertical, ToneTokens.Spacing.space3)
            .background(theme.colors.bgSurface.color(for: colorScheme))
        }
    }
}

private struct ChatMessageBubbleView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let item: ChatMessageUIItem
    let callbacks: ToneIRCallbacks

    var body: some View {
        let isUser = item.message.role == .user

        HStack {
            if isUser {
                Spacer(minLength: ToneTokens.Spacing.space8)
            }

            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                if !isUser && !item.message.toolCalls.isEmpty {
                    toolCallsSection(item.message.toolCalls)
                }

                if !item.message.content.isEmpty {
                    if isUser {
                        Text(item.message.content)
                            .toneFont(.base, weight: .regular)
                            .foregroundStyle(theme.colors.inkOnPrimary.color(for: colorScheme))
                            .textSelection(.enabled)
                    } else {
                        ChatMarkdownContentView(content: item.message.content)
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

                if let doc = item.inlineToneIR {
                    ToneIRDocumentView(document: doc, callbacks: callbacks)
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
                isUser ? .clear : theme.colors.border.color(for: colorScheme),
                radius: ToneTokens.Radii.lg,
                lineWidth: isUser ? 0.0 : 1.0
            )

            if !isUser {
                Spacer(minLength: ToneTokens.Spacing.space4)
            }
        }
    }

    private func toolCallsSection(_ calls: [ChatToolCall]) -> some View {
        let summary = ChatViewModel.toolCallsSummaryText(for: calls)
        let tracePayload = calls.map { call in
            // l2-diagnostic
            "\(call.toolName) [\(call.status.rawValue)] \(call.humanSummary)"
        }.joined(separator: "\n")

        return VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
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

private struct ChatMarkdownContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let content: String

    var body: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            ForEach(Array(parsedBlocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .heading(text):
                    renderInline(text)
                        .toneFont(.base, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        .padding(.top, ToneTokens.Spacing.space1)

                case let .quote(text):
                    HStack(alignment: .top, spacing: ToneTokens.Spacing.space2) {
                        Rectangle()
                            .fill(theme.colors.borderStrong.color(for: colorScheme))
                            .frame(width: 2)
                        renderInline(text)
                            .toneFont(.caption, weight: .regular)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                    }
                    .padding(.vertical, ToneTokens.Spacing.space1)

                case let .bullet(text):
                    HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                        Text("•")
                            .toneFont(.base, weight: .semibold)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        renderInline(text)
                            .toneFont(.base, weight: .regular)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    }

                case let .paragraph(text):
                    renderInline(text)
                        .toneFont(.base, weight: .regular)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                }
            }
        }
        .textSelection(.enabled)
    }

    private enum MarkdownBlock {
        case heading(String)
        case quote(String)
        case bullet(String)
        case paragraph(String)
    }

    private var parsedBlocks: [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            if !paragraphBuffer.isEmpty {
                result.append(.paragraph(paragraphBuffer.joined(separator: "\n")))
                paragraphBuffer.removeAll(keepingCapacity: true)
            }
        }

        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                result.append(.heading(String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                result.append(.heading(String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                result.append(.heading(String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("> ") {
                flushParagraph()
                result.append(.quote(String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                result.append(.bullet(String(trimmed.dropFirst(2))))
            } else {
                paragraphBuffer.append(rawLine)
            }
        }
        flushParagraph()
        return result
    }

    private func renderInline(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attributed = try? AttributedString(markdown: text, options: options) {
            return Text(attributed)
        }
        return Text(text)
    }
}
