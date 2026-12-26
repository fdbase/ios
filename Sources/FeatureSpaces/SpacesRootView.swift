import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 spaces explorer with directory tree drill-down, read-only file preview,
/// global/space search, and `ui-manifest` mobile fallback summary cards.
public struct SpacesRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: SpacesViewModel?
    private let initialSpaceSlug: String?

    public init(
        viewModel: SpacesViewModel? = nil,
        initialSpaceSlug: String? = nil
    ) {
        self.viewModel = viewModel
        self.initialSpaceSlug = initialSpaceSlug
    }

    public var body: some View {
        if let viewModel {
            SpacesContentView(viewModel: viewModel, initialSpaceSlug: initialSpaceSlug)
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "空间")
                Spacer()
                ToneEmptyState(
                    systemImage: "folder",
                    title: "空间已就绪",
                    message: "连接工作区后可浏览空间目录与文档。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct SpacesContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: SpacesViewModel
    let initialSpaceSlug: String?

    var body: some View {
        VStack(spacing: 0) {
            ToneHeaderBar(
                title: headerTitle,
                subtitle: headerSubtitle,
                leading: {
                    if viewModel.pane != .list {
                        ToneIconButton(
                            systemImage: "chevron.left",
                            accessibilityLabel: "返回上一级"
                        ) {
                            Task { _ = await viewModel.navigateUp() }
                        }
                    }
                },
                trailing: {
                    if viewModel.pane == .list {
                        ToneIconButton(
                            systemImage: "arrow.clockwise",
                            accessibilityLabel: "刷新空间列表",
                            isDisabled: viewModel.isLoading
                        ) {
                            Task { await viewModel.loadSpaces() }
                        }
                    }
                }
            )

            if viewModel.pane != .filePreview {
                searchBar
            }

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                    if viewModel.isOffline {
                        ToneInlineBanner(
                            title: "当前处于离线模式",
                            message: "正在展示本地缓存的空间列表。",
                            tone: .neutral
                        )
                    }

                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            viewModel.clearError()
                            Task { await viewModel.loadSpaces() }
                        }
                    }

                    switch viewModel.pane {
                    case .list:
                        spacesListContent
                    case .tree:
                        treeContent
                    case .filePreview:
                        filePreviewContent
                    case .search:
                        searchContent
                    }
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.vertical, ToneTokens.Spacing.space4)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
        .task(id: initialSpaceSlug) {
            if viewModel.spaces.isEmpty && !viewModel.isLoading {
                await viewModel.loadSpaces()
            }
            if let initialSpaceSlug, !initialSpaceSlug.isEmpty {
                await viewModel.openSpaceBySlug(initialSpaceSlug)
            }
        }
    }

    private var headerTitle: String {
        switch viewModel.pane {
        case .list:
            return "空间"
        case .tree:
            return viewModel.activeSpace?.name ?? "目录"
        case .filePreview:
            return viewModel.previewFile?.name
                ?? viewModel.previewMedia?.title
                ?? viewModel.unsupportedPreviewMetadata?.name
                ?? "文档预览"
        case .search:
            return "搜索结果"
        }
    }

    private var headerSubtitle: String? {
        switch viewModel.pane {
        case .tree:
            return viewModel.currentPath.isEmpty ? nil : viewModel.currentPath
        case .filePreview:
            return viewModel.previewFile?.path
                ?? viewModel.previewMedia?.filename
                ?? viewModel.unsupportedPreviewMetadata?.path
        default:
            return nil
        }
    }

    private var searchBar: some View {
        HStack(spacing: ToneTokens.Spacing.space2) {
            ToneTextField(
                placeholder: viewModel.activeSpace == nil ? "搜索全部空间文档" : "搜索当前空间",
                text: $viewModel.searchQuery,
                accessibilityIdentifier: "spaces_search_input"
            )
            .onSubmit {
                Task { await viewModel.submitSearch() }
            }

            ToneButton(
                "搜索",
                variant: .secondary,
                isLoading: viewModel.isSearching,
                isDisabled: viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                accessibilityIdentifier: "spaces_search_btn"
            ) {
                Task { await viewModel.submitSearch() }
            }
        }
        .padding(.horizontal, ToneTokens.Spacing.space4)
        .padding(.top, ToneTokens.Spacing.space3)
    }

    @ViewBuilder
    private var spacesListContent: some View {
        if viewModel.isLoading && viewModel.spaces.isEmpty {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在加载空间列表…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if viewModel.spaces.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "folder",
                    title: "暂无可用空间",
                    message: "当前账号尚未加入任何团队空间。"
                )
            }
        } else {
            ForEach(viewModel.spaces) { space in
                Button {
                    Task { await viewModel.openSpace(space) }
                } label: {
                    ToneCard {
                        HStack(spacing: ToneTokens.Spacing.space3) {
                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                                Text(space.name)
                                    .toneFont(.base, weight: .semibold)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                if let desc = space.description, !desc.isEmpty {
                                    Text(desc)
                                        .toneFont(.caption, weight: .regular)
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: ToneTokens.Spacing.space2)
                            Text("\(space.fileCount) 项")
                                .toneFont(.xs, weight: .medium, monospacedDigits: true)
                                .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                            Image(systemName: "chevron.right")
                                .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        }
                    }
                }
                .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleCard))
            }
        }

        if !viewModel.nativeWidgets.isEmpty
            || !viewModel.dynamicSlots.isEmpty
            || !viewModel.fallbackCards.isEmpty {
            spaceExtensionsSection
        }
    }

    private var spaceExtensionsSection: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            Text("扩展功能")
                .toneFont(.lg, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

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

            spaceNativeWidgetsList
            spaceDynamicSlotsList
            spaceFallbackCardsList
        }
    }

    private var spaceNativeWidgetsList: some View {
        ForEach(viewModel.nativeWidgets) { widget in
            ToneIRDocumentView(
                document: widget.document,
                callbacks: viewModel.makeToneIRCallbacks(expectedExtensionID: widget.slot.extensionID)
            )
        }
    }

    private var spaceDynamicSlotsList: some View {
        ForEach(viewModel.dynamicSlots) { item in
            DynamicToneIRSlotView(
                controller: viewModel.dynamicController(for: item),
                onOpenApproval: { approvalID in
                    viewModel.openApprovalDetail(approvalID)
                },
                onOpenExternalURL: { url in
                    viewModel.openExternalURL(url)
                }
            )
        }
    }

    private var spaceFallbackCardsList: some View {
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

    @ViewBuilder
    private var treeContent: some View {
        if viewModel.isLoading && viewModel.treeNodes.isEmpty {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在读取目录…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if viewModel.treeNodes.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "doc",
                    title: "当前目录为空",
                    message: "此目录下暂无文件或子目录。"
                )
            }
        } else {
            ToneCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(viewModel.treeNodes.enumerated()), id: \.element.id) { index, node in
                        if index > 0 {
                            ToneDivider(subtle: true)
                                .padding(.leading, ToneTokens.Spacing.space4)
                        }
                        Button {
                            Task { await viewModel.openTreeNode(node) }
                        } label: {
                            HStack(spacing: ToneTokens.Spacing.space3) {
                                Image(systemName: treeNodeIcon(for: node))
                                    .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .regular))
                                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                                    Text(node.name)
                                        .toneFont(.base, weight: .medium)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                        .lineLimit(1)

                                    if node.kind == .file {
                                        Text(HumanFormat.byteSize(node.sizeBytes))
                                            .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                    }
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                                    .foregroundStyle(theme.colors.inkFaint.color(for: colorScheme))
                            }
                            .padding(.horizontal, ToneTokens.Spacing.space4)
                            .padding(.vertical, ToneTokens.Spacing.space3)
                            .frame(minHeight: ToneTokens.TouchTargets.iosMinPt, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var filePreviewContent: some View {
        if viewModel.isLoading {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在加载文档内容…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if let media = viewModel.previewMedia {
            ToneCard {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Text(HumanFormat.byteSize(media.sizeBytes))
                            .toneFont(.xs, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        if let mimeLabel = HumanFormat.mimeTypeLabel(media.mimeType) {
                            ToneBadge(mimeLabel, tone: .neutral)
                        }
                        Spacer()
                        ToneBadge("只读预览", tone: .neutral)
                    }

                    ToneDivider(subtle: true)

                    switch media.kind {
                    case .image:
                        ToneImagePreviewView(media: media)
                    case .pdf:
                        TonePDFPreviewView(media: media, compactInline: false)
                    }
                }
            }
        } else if let meta = viewModel.unsupportedPreviewMetadata {
            ToneCard {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Text(HumanFormat.byteSize(meta.sizeBytes))
                            .toneFont(.xs, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        if let mimeLabel = HumanFormat.mimeTypeLabel(meta.mimeType) {
                            ToneBadge(mimeLabel, tone: .neutral)
                        }
                        Spacer()
                        ToneBadge("只读安全保护", tone: .neutral)
                    }

                    ToneDivider(subtle: true)

                    ToneEmptyState(
                        systemImage: meta.isBlockedActiveType ? "shield.slash" : "doc",
                        title: meta.isBlockedActiveType ? "不支持内联渲染此文件类型" : "暂不支持移动端内联预览",
                        message: meta.isBlockedActiveType
                            ? "为防范脚本风险，此类活动文档不会在移动端内联执行，请在桌面端受控环境中查看。"
                            : "此二进制文件暂不支持移动端直接预览，请在电脑端打开查看。"
                    )
                }
            }
        } else if let file = viewModel.previewFile {
            ToneCard {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Text(HumanFormat.byteSize(file.sizeBytes))
                            .toneFont(.xs, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        if let mimeLabel = HumanFormat.mimeTypeLabel(file.mimeType) {
                            ToneBadge(mimeLabel, tone: .neutral)
                        }
                        Spacer()
                        ToneBadge("只读预览", tone: .neutral)
                    }

                    ToneDivider(subtle: true)

                    if file.content.isEmpty {
                        Text("（空文档）")
                            .toneFont(.base, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if isMarkdownFile(file) {
                        ToneMarkdownView(
                            content: file.content,
                            onLoadMedia: { reference in
                                await viewModel.loadInlineMarkdownMedia(
                                    rawSource: reference.source,
                                    altText: reference.alt
                                )
                            }
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(file.content)
                            .toneFont(.base, weight: .regular)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        } else {
            ToneCard {
                ToneEmptyState(
                    systemImage: "doc.questionmark",
                    title: "暂无可预览内容",
                    message: "请返回目录重新选择文件。"
                )
            }
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        if viewModel.isSearching {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在搜索工作区文档…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if viewModel.searchHits.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "magnifyingglass",
                    title: "未找到相关内容",
                    message: "请尝试更换关键词后重新搜索。"
                )
            }
        } else {
            ForEach(viewModel.searchHits) { hit in
                Button {
                    Task { await viewModel.openSearchHit(hit) }
                } label: {
                    ToneCard {
                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                            HStack(spacing: ToneTokens.Spacing.space2) {
                                Text(hit.title)
                                    .toneFont(.base, weight: .semibold)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    .lineLimit(1)
                                Spacer()
                                if !hit.spaceSlug.isEmpty {
                                    ToneBadge(hit.spaceSlug, tone: .neutral)
                                }
                            }

                            if !hit.snippet.isEmpty {
                                Text(hit.snippet)
                                    .toneFont(.caption, weight: .regular)
                                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                    .lineLimit(3)
                            }
                        }
                    }
                }
                .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleCard))
            }
        }
    }

    private func isMarkdownFile(_ file: FileContent) -> Bool {
        SpaceMediaSafetyPolicy.classify(path: file.path, mimeType: file.mimeType) == .markdown
    }

    private func treeNodeIcon(for node: FileTreeNode) -> String {
        guard node.kind == .file else { return "folder" }
        switch SpaceMediaSafetyPolicy.classify(path: node.path, mimeType: node.mimeType) {
        case .image:
            return "photo"
        case .pdf:
            return "doc.richtext"
        case .markdown, .text:
            return "doc.text"
        case .unsupportedBinary:
            return "doc"
        }
    }
}
