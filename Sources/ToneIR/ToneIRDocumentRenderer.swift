import FDBCore
import SwiftUI
import ToneUI

/// Pure SwiftUI `@ViewBuilder` dispatcher for all 14 canonical L1 Tone IR blocks
/// (ZERO `AnyView`, ZERO `UUID()` inside `body`, ZERO `WKWebView`).
public struct ToneIRBlockView: View {
    private let block: ToneIRBlock
    private let callbacks: ToneIRCallbacks

    public init(block: ToneIRBlock, callbacks: ToneIRCallbacks = ToneIRCallbacks()) {
        self.block = block
        self.callbacks = callbacks
    }

    public var body: some View {
        switch block.blockType {
        case .appPage:
            ToneAppPageBlockView(block: block, callbacks: callbacks)
        case .splitMasterDetail:
            ToneSplitMasterDetailBlockView(block: block, callbacks: callbacks)
        case .tabsContainer:
            ToneTabsContainerBlockView(block: block, callbacks: callbacks)
        case .propertyDrawer:
            TonePropertyDrawerBlockView(block: block, callbacks: callbacks)
        case .metricStrip:
            ToneMetricStripBlockView(block: block)
        case .chartBlock:
            ToneChartBlockView(block: block)
        case .dataGridBlock:
            ToneDataGridBlockView(block: block)
        case .kanbanBlock:
            ToneKanbanBlockView(block: block)
        case .filterBarBlock:
            ToneFilterBarBlockView(block: block, callbacks: callbacks)
        case .formBlock:
            ToneFormBlockView(block: block, callbacks: callbacks)
        case .diffReviewBlock:
            ToneDiffReviewBlockView(block: block)
        case .approvalActionCard:
            ToneApprovalActionCardBlockView(block: block, callbacks: callbacks)
        case .exportDocButton:
            ToneExportDocButtonBlockView(block: block, callbacks: callbacks)
        case .runAgentButton:
            ToneRunAgentButtonBlockView(block: block, callbacks: callbacks)
        case .none:
            ToneInlineBanner(
                title: "暂不支持此内容块",
                message: "当前版本无法展示该视图，请更新应用或在桌面端打开。",
                tone: .warning
            )
        }
    }
}

/// Security-gated native renderer for a complete L1 Tone IR (`tone.blocks/v1`) document.
public struct ToneIRDocumentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let document: ToneIRDocument
    private let callbacks: ToneIRCallbacks
    private let validator: any ToneIRValidator

    public init(
        document: ToneIRDocument,
        callbacks: ToneIRCallbacks = ToneIRCallbacks(),
        validator: any ToneIRValidator = DefaultToneIRValidator.shared
    ) {
        self.document = document
        self.callbacks = callbacks
        self.validator = validator
    }

    public var body: some View {
        switch validator.validate(document) {
        case .valid:
            let topLevel = IndexedToneIRBlock.wrap(document.topLevelBlocks, prefix: "doc")
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.sectionGap) {
                if document.root == nil,
                   (document.title?.isEmpty == false) || (document.description?.isEmpty == false) {
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1_5) {
                        if let title = document.title, !title.isEmpty {
                            Text(title)
                                .toneFont(.xlPlus, weight: .semibold)
                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        }
                        if let description = document.description, !description.isEmpty {
                            Text(description)
                                .toneFont(.caption, weight: .regular)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        }
                    }
                }

                ForEach(topLevel) { item in
                    ToneIRBlockView(block: item.block, callbacks: callbacks)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case let .invalid(issues):
            let diag = issues.map { "\($0.code) @ \($0.path): \($0.message)" }.joined(separator: "\n")
            ToneErrorView(
                model: ToneErrorUiModel(
                    title: "此视图暂时无法展示",
                    message: "视图内容未通过安全校验，已自动拦截。",
                    diagnostic: diag
                )
            )
        }
    }
}

/// Resolves a `UIManifestSlot` via `SlotDegrader` and renders either native L1 blocks,
/// live dynamic/compact Tone IR (`tone_ir_compact` / `tone_ir_endpoint`) via `DynamicToneIRSlotView`,
/// a graceful mobile fallback summary card when offline, or hides the slot cleanly.
public struct ToneIRSlotView: View {
    public typealias DynamicControllerProvider = @MainActor (
        UIManifestSlot,
        String,
        MobileFallbackPolicy?,
        String?
    ) -> DynamicToneIRSlotController

    private let slot: UIManifestSlot
    private let allowedEntryOrigins: [String]
    private let locale: ErrorLocale
    private let callbacks: ToneIRCallbacks
    private let dynamicControllerProvider: DynamicControllerProvider?
    private let onOpenApproval: ((String?) -> Void)?

    public init(
        slot: UIManifestSlot,
        allowedEntryOrigins: [String] = [],
        locale: ErrorLocale = .zh,
        callbacks: ToneIRCallbacks = ToneIRCallbacks(),
        dynamicControllerProvider: DynamicControllerProvider? = nil,
        onOpenApproval: ((String?) -> Void)? = nil
    ) {
        self.slot = slot
        self.allowedEntryOrigins = allowedEntryOrigins
        self.locale = locale
        self.callbacks = callbacks
        self.dynamicControllerProvider = dynamicControllerProvider
        self.onOpenApproval = onOpenApproval
    }

    public var body: some View {
        switch SlotDegrader.resolve(slot: slot, allowedEntryOrigins: allowedEntryOrigins) {
        case let .renderNativeL1(_, document):
            ToneIRDocumentView(document: document, callbacks: callbacks)
        case let .renderDynamicToneIR(resolvedSlot, endpointPath, fallback, safeEntryURL):
            if let dynamicControllerProvider {
                DynamicToneIRSlotView(
                    controller: dynamicControllerProvider(resolvedSlot, endpointPath, fallback, safeEntryURL),
                    locale: locale,
                    onOpenApproval: onOpenApproval,
                    onOpenExternalURL: safeEntryURL == nil ? nil : { url in
                        callbacks.onOpenExternalURL(url)
                    }
                )
            } else if let embedded = resolvedSlot.meta?.toneIR,
                      DefaultToneIRValidator.shared.validate(embedded).isValid {
                ToneIRDocumentView(document: embedded, callbacks: callbacks)
            } else {
                UIManifestFallbackCard(
                    slot: resolvedSlot,
                    fallback: fallback ?? MobileFallbackPolicy(mode: .toneIRCompact),
                    safeEntryURL: safeEntryURL,
                    locale: locale,
                    onOpenInBrowser: safeEntryURL == nil ? nil : { url in
                        callbacks.onOpenExternalURL(url)
                    }
                )
            }
        case let .renderSummaryCard(resolvedSlot, fallback, safeEntryURL):
            UIManifestFallbackCard(
                slot: resolvedSlot,
                fallback: fallback,
                safeEntryURL: safeEntryURL,
                locale: locale,
                onOpenInBrowser: safeEntryURL == nil ? nil : { url in
                    callbacks.onOpenExternalURL(url)
                }
            )
        case .hideSlot:
            EmptyView()
        case let .rejected(reason):
            ToneErrorView(
                model: ToneErrorUiModel(
                    title: locale == .zh ? "此扩展视图暂不可用" : "Extension view unavailable",
                    message: locale == .zh
                        ? "该扩展视图未通过移动端安全校验。"
                        : "This extension view did not pass mobile security checks.",
                    diagnostic: reason
                )
            )
        }
    }
}
