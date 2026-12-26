import FDBCore
import FDBPersistence
import SwiftUI
import ToneUI

/// Executable destination triggered by selecting a row in the global `⌘K` Command Palette.
public enum CommandPaletteActionKind: Sendable, Equatable, Hashable {
    case openConversation(conversationID: String)
    case openSpace(slug: String)
    case openApproval(approvalID: String)
    case startVoiceCapture
    case createNewConversation
    case switchTab(FDBMainTab)
}

/// Pure display & routing model for an entry in the global `⌘K` Command Palette.
public struct CommandPaletteEntry: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let systemImage: String
    public let categoryLabel: String
    public let action: CommandPaletteActionKind

    public init(
        id: String,
        title: String,
        subtitle: String,
        systemImage: String,
        categoryLabel: String,
        action: CommandPaletteActionKind
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.categoryLabel = categoryLabel
        self.action = action
    }

    public static var defaultQuickActions: [CommandPaletteEntry] {
        [
            CommandPaletteEntry(
                id: "action:new_chat",
                title: "新建工作区对话",
                subtitle: "在指挥中心立即发起新会话",
                systemImage: "plus.bubble",
                categoryLabel: "快捷操作",
                action: .createNewConversation
            ),
            CommandPaletteEntry(
                id: "action:voice_start",
                title: "开始随手录音",
                subtitle: "启动防打断本地分段会议录音",
                systemImage: "mic.fill",
                categoryLabel: "快捷操作",
                action: .startVoiceCapture
            ),
            CommandPaletteEntry(
                id: "action:approvals",
                title: "查看待办审批",
                subtitle: "前往人工审批队列核验请求",
                systemImage: "checkmark.square",
                categoryLabel: "导航",
                action: .switchTab(.approvals)
            ),
            CommandPaletteEntry(
                id: "action:spaces",
                title: "浏览工作区空间",
                subtitle: "查阅团队空间文件与知识库",
                systemImage: "folder",
                categoryLabel: "导航",
                action: .switchTab(.spaces)
            ),
            CommandPaletteEntry(
                id: "action:settings",
                title: "打开工作区设置",
                subtitle: "管理外观模式、会话与多工作区切换",
                systemImage: "slider.horizontal.3",
                categoryLabel: "导航",
                action: .switchTab(.settings)
            ),
        ]
    }

    /// Maps a sub-millisecond SQLite FTS5 ``OfflineSearchHit`` into a navigable ``CommandPaletteEntry``.
    public static func fromOfflineSearchHit(_ hit: OfflineSearchHit) -> CommandPaletteEntry {
        switch hit.entityKind {
        case .conversation:
            return CommandPaletteEntry(
                id: "fts:conv:\(hit.entityID)",
                title: hit.title.isEmpty ? "工作区对话" : hit.title,
                subtitle: hit.snippet.isEmpty ? "历史对话记录" : String(hit.snippet.prefix(96)),
                systemImage: "bubble.left.and.bubble.right",
                categoryLabel: "对话",
                action: .openConversation(conversationID: hit.entityID)
            )
        case .message:
            let targetConvID = (hit.spaceSlug?.isEmpty == false ? hit.spaceSlug : nil) ?? hit.entityID
            return CommandPaletteEntry(
                id: "fts:msg:\(hit.entityID)",
                title: hit.snippet.isEmpty ? "对话消息匹配" : String(hit.snippet.prefix(64)),
                subtitle: "点击打开所属工作区对话",
                systemImage: "text.bubble",
                categoryLabel: "消息",
                action: .openConversation(conversationID: targetConvID)
            )
        case .space:
            let slug = (hit.spaceSlug?.isEmpty == false ? hit.spaceSlug : nil) ?? hit.entityID
            return CommandPaletteEntry(
                id: "fts:space:\(hit.entityID)",
                title: hit.title.isEmpty ? slug : hit.title,
                subtitle: hit.snippet.isEmpty ? "工作区空间" : String(hit.snippet.prefix(96)),
                systemImage: "folder",
                categoryLabel: "空间",
                action: .openSpace(slug: slug)
            )
        case .approval:
            return CommandPaletteEntry(
                id: "fts:approval:\(hit.entityID)",
                title: hit.title.isEmpty ? "待办审批事项" : hit.title,
                subtitle: hit.snippet.isEmpty ? "人工确认审批项" : String(hit.snippet.prefix(96)),
                systemImage: "checkmark.shield",
                categoryLabel: "审批",
                action: .openApproval(approvalID: hit.entityID)
            )
        }
    }
}

/// Pure Tone UI v1.3 global `⌘K` Command Palette sheet backed by sub-millisecond SQLite FTS5 offline search.
struct ShellCommandPaletteSheet: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @Binding var query: String
    let entries: [CommandPaletteEntry]
    let onSelect: (CommandPaletteEntry) -> Void
    let onClose: () -> Void

    var body: some View {
        ToneSheet(title: "搜索与快捷指令", onClose: onClose) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                ToneTextField(
                    label: "全局离线检索",
                    placeholder: "搜索对话、空间、审批或快捷操作…",
                    text: $query,
                    accessibilityIdentifier: "fdb.command_palette.input"
                )
                .onSubmit {
                    if let first = entries.first {
                        onSelect(first)
                    }
                }

                HStack {
                    Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "推荐快捷操作" : "检索结果")
                        .toneFont(.xs, weight: .medium)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    Spacer()
                    Text("\(entries.count) 项")
                        .toneFont(.xs, weight: .medium, monospacedDigits: true)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }

                if entries.isEmpty {
                    ToneEmptyState(
                        systemImage: "magnifyingglass",
                        title: "未找到匹配内容",
                        message: "可尝试更换关键词，或清空输入框查看快捷指令。"
                    )
                    .padding(.vertical, ToneTokens.Spacing.space6)
                } else {
                    ScrollView {
                        LazyVStack(spacing: ToneTokens.Spacing.space2) {
                            ForEach(entries) { entry in
                                Button {
                                    onSelect(entry)
                                } label: {
                                    HStack(spacing: ToneTokens.Spacing.space3) {
                                        Image(systemName: entry.systemImage)
                                            .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .medium))
                                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                            .frame(width: ToneTokens.TouchTargets.iconXl, height: ToneTokens.TouchTargets.iconXl)

                                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                                            Text(entry.title)
                                                .toneFont(.sm, weight: .semibold)
                                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                                .lineLimit(1)
                                            Text(entry.subtitle)
                                                .toneFont(.xs, weight: .regular)
                                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: ToneTokens.Spacing.space2)

                                        ToneBadge(entry.categoryLabel, tone: .neutral)
                                    }
                                    .padding(.horizontal, ToneTokens.Spacing.space3)
                                    .padding(.vertical, ToneTokens.Spacing.space2)
                                    .frame(maxWidth: .infinity, minHeight: ToneTokens.TouchTargets.iosMinPt, alignment: .leading)
                                    .background(theme.colors.bgCard.color(for: colorScheme))
                                    .clipShape(.rect(cornerRadius: ToneTokens.Radii.md, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: ToneTokens.Radii.md, style: .continuous)
                                            .strokeBorder(
                                                theme.colors.borderColor(subtle: true, for: colorScheme, contrast: colorSchemeContrast),
                                                lineWidth: 1
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("fdb.command_palette.item.\(entry.id)")
                            }
                        }
                    }
                }
            }
            .padding(ToneTokens.Spacing.space4)
            .background(
                Button("关闭指令面板") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
                .opacity(0.0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            )
        }
    }
}
