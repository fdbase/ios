import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 Ontology explorer (L0 label:「关联内容」per IOS Constitution §3.1):
/// space/namespace browser, object list & detail with linked relation traversal, and
/// governed Kinetic Action dry-run / execution with HITL approval handoff.
public struct OntologyRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: OntologyViewModel?
    private let initialSpaceSlug: String?
    private let initialNamespace: String?
    private let initialObjectType: String?
    private let initialObjectID: String?
    private let onNavigateBack: (() -> Void)?

    public init(
        viewModel: OntologyViewModel? = nil,
        initialSpaceSlug: String? = nil,
        initialNamespace: String? = nil,
        initialObjectType: String? = nil,
        initialObjectID: String? = nil,
        onNavigateBack: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.initialSpaceSlug = initialSpaceSlug
        self.initialNamespace = initialNamespace
        self.initialObjectType = initialObjectType
        self.initialObjectID = initialObjectID
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        if let viewModel {
            OntologyContentView(
                viewModel: viewModel,
                initialSpaceSlug: initialSpaceSlug,
                initialNamespace: initialNamespace,
                initialObjectType: initialObjectType,
                initialObjectID: initialObjectID,
                onNavigateBack: onNavigateBack
            )
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "关联内容")
                Spacer()
                ToneEmptyState(
                    systemImage: "point.3.connected.trianglepath.dotted",
                    title: "关联内容已就绪",
                    message: "连接工作区后可浏览业务实体关系并执行受控操作。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct OntologyContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: OntologyViewModel
    let initialSpaceSlug: String?
    let initialNamespace: String?
    let initialObjectType: String?
    let initialObjectID: String?
    let onNavigateBack: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            ToneHeaderBar(
                title: viewModel.pane == .objectDetail ? (viewModel.activeObject?.title ?? "实体详情") : "关联内容",
                subtitle: headerSubtitle,
                leading: {
                    ToneIconButton(
                        systemImage: "chevron.left",
                        accessibilityLabel: "返回"
                    ) {
                        if !viewModel.navigateUp() {
                            onNavigateBack?()
                        }
                    }
                },
                trailing: {
                    ToneIconButton(
                        systemImage: "arrow.clockwise",
                        accessibilityLabel: "刷新关联内容",
                        isDisabled: viewModel.isLoading
                    ) {
                        Task {
                            await viewModel.load(
                                initialSpaceSlug: viewModel.selectedSpaceSlug ?? initialSpaceSlug,
                                initialNamespace: viewModel.selectedSchema?.namespace ?? initialNamespace,
                                initialObjectType: viewModel.selectedObjectType?.id ?? initialObjectType
                            )
                        }
                    }
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            viewModel.clearError()
                            Task { await viewModel.load(initialSpaceSlug: viewModel.selectedSpaceSlug) }
                        }
                    }

                    switch viewModel.pane {
                    case .objects:
                        objectsBrowserContent
                    case .objectDetail:
                        objectDetailContent
                    }
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.vertical, ToneTokens.Spacing.space4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
        .task(id: "\(initialSpaceSlug ?? "")::\(initialNamespace ?? "")::\(initialObjectType ?? "")::\(initialObjectID ?? "")") {
            if viewModel.spaces.isEmpty && !viewModel.isLoading {
                await viewModel.load(
                    initialSpaceSlug: initialSpaceSlug,
                    initialNamespace: initialNamespace,
                    initialObjectType: initialObjectType,
                    initialObjectID: initialObjectID
                )
            }
        }
        .sheet(item: $viewModel.selectedAction) { action in
            OntologyActionSheet(action: action, viewModel: viewModel)
                .presentationDetents([.large])
        }
    }

    private var headerSubtitle: String? {
        switch viewModel.pane {
        case .objects:
            if let typeDef = viewModel.selectedObjectType {
                return "\(typeDef.localizedTitle) · \(viewModel.totalObjects) 项"
            }
            return viewModel.selectedSpaceSlug
        case .objectDetail:
            return viewModel.activeObject?.objectType
        }
    }

    @ViewBuilder
    private var objectsBrowserContent: some View {
        if viewModel.spaces.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ForEach(viewModel.spaces) { space in
                        ToneChip(
                            space.name.isEmpty ? space.slug : space.name,
                            isSelected: viewModel.selectedSpaceSlug == space.slug
                        ) {
                            Task { await viewModel.selectSpace(slug: space.slug) }
                        }
                    }
                }
            }
        }

        if viewModel.schemas.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ForEach(viewModel.schemas) { schema in
                        ToneChip(
                            schema.namespace,
                            isSelected: viewModel.selectedSchema?.namespace == schema.namespace
                        ) {
                            Task { await viewModel.selectSchema(schema) }
                        }
                    }
                }
            }
        }

        if !viewModel.availableObjectTypes.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ForEach(viewModel.availableObjectTypes) { objectType in
                        ToneChip(
                            objectType.localizedTitle,
                            isSelected: viewModel.selectedObjectType?.id == objectType.id
                        ) {
                            Task { await viewModel.selectObjectType(objectType) }
                        }
                    }
                }
            }
        }

        if viewModel.isLoading && viewModel.objects.isEmpty {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在加载业务实体…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if viewModel.schemas.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "point.3.connected.trianglepath.dotted",
                    title: "暂无关联模型",
                    message: "当前空间尚未配置实体关系模型。"
                )
            }
        } else if viewModel.objects.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "tray",
                    title: "暂无实体记录",
                    message: "当前实体类型下还没有可展示的数据。"
                )
            }
        } else {
            ToneCard(padding: 0) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(viewModel.objects.enumerated()), id: \.element.id) { index, obj in
                        if index > 0 {
                            ToneDivider(subtle: true)
                                .padding(.leading, ToneTokens.Spacing.space4)
                        }
                        Button {
                            Task { await viewModel.openObject(obj) }
                        } label: {
                            HStack(spacing: ToneTokens.Spacing.space3) {
                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                                    Text(obj.title)
                                        .toneFont(.base, weight: .medium)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                        .lineLimit(1)
                                    let preview = summarizeProperties(obj)
                                    if !preview.isEmpty {
                                        Text(preview)
                                            .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: ToneTokens.Spacing.space2)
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
                        .accessibilityIdentifier("ontology_object_\(obj.id)")
                    }
                }
            }
        }

        if !viewModel.availableActions.isEmpty {
            actionsSection
        }

        if !viewModel.recentExecutions.isEmpty {
            recentExecutionsSection
        }
    }

    @ViewBuilder
    private var objectDetailContent: some View {
        if let obj = viewModel.activeObject {
            ToneCard {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Text(obj.title)
                            .toneFont(.lg, weight: .semibold)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        Spacer()
                        ToneBadge(obj.objectType, tone: .neutral)
                    }

                    ToneDivider(subtle: true)

                    let sortedKeys = obj.properties.keys.sorted()
                    if sortedKeys.isEmpty {
                        Text("暂无可展示属性。")
                            .toneFont(.sm, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    } else {
                        ForEach(sortedKeys, id: \.self) { key in
                            if let value = obj.properties[key] {
                                HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space3) {
                                    Text(viewModel.propertyLabel(for: key, objectTypeID: obj.objectType))
                                        .toneFont(.xs, weight: .medium)
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                        .frame(width: 96, alignment: .leading)
                                    Text(TableRecord.formatJSONValue(value))
                                        .toneFont(.sm, weight: .regular, monospacedDigits: true)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                        .textSelection(.enabled)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
            }

            if viewModel.isLoadingLinks {
                ToneCard {
                    HStack(spacing: ToneTokens.Spacing.space3) {
                        ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                        Text("正在加载关联实体…")
                            .toneFont(.sm, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    }
                }
            } else if !viewModel.linkedGroups.isEmpty {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    Text("关联实体")
                        .toneFont(.lg, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                    ForEach(viewModel.linkedGroups) { group in
                        ToneCard(padding: 0) {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack {
                                    Text(group.linkType.localizedTitle)
                                        .toneFont(.sm, weight: .semibold)
                                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                    Spacer()
                                    ToneBadge("\(group.objects.count) 项", tone: .neutral)
                                }
                                .padding(.horizontal, ToneTokens.Spacing.space4)
                                .padding(.vertical, ToneTokens.Spacing.space2)

                                ToneDivider(subtle: true)

                                ForEach(Array(group.objects.enumerated()), id: \.element.id) { idx, linked in
                                    if idx > 0 {
                                        ToneDivider(subtle: true)
                                            .padding(.leading, ToneTokens.Spacing.space4)
                                    }
                                    Button {
                                        Task { await viewModel.openObject(linked) }
                                    } label: {
                                        HStack {
                                            Text(linked.title)
                                                .toneFont(.base, weight: .medium)
                                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                                .lineLimit(1)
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
            }

            if !viewModel.availableActions.isEmpty {
                actionsSection
            }
        }
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            Text("可执行操作")
                .toneFont(.lg, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

            ToneCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(viewModel.availableActions.enumerated()), id: \.element.id) { index, action in
                        if index > 0 {
                            ToneDivider(subtle: true)
                                .padding(.leading, ToneTokens.Spacing.space4)
                        }
                        Button {
                            viewModel.presentActionSheet(action)
                        } label: {
                            HStack(spacing: ToneTokens.Spacing.space3) {
                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                                    Text(action.localizedTitle)
                                        .toneFont(.base, weight: .medium)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    if let desc = ResilientDecode.nonBlank(action.description) {
                                        Text(desc)
                                            .toneFont(.xs, weight: .regular)
                                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: ToneTokens.Spacing.space2)
                                if action.alwaysRequiresApproval {
                                    ToneBadge("需审批", tone: .warning)
                                }
                                Image(systemName: "play.circle")
                                    .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .medium))
                                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                            }
                            .padding(.horizontal, ToneTokens.Spacing.space4)
                            .padding(.vertical, ToneTokens.Spacing.space3)
                            .frame(minHeight: ToneTokens.TouchTargets.iosMinPt, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("ontology_action_\(action.id)")
                    }
                }
            }
        }
    }

    private var recentExecutionsSection: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            Text("最近执行记录")
                .toneFont(.lg, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

            ToneCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(viewModel.recentExecutions.prefix(5).enumerated()), id: \.element.id) { index, exec in
                        if index > 0 {
                            ToneDivider(subtle: true)
                                .padding(.leading, ToneTokens.Spacing.space4)
                        }
                        HStack(spacing: ToneTokens.Spacing.space2) {
                            Text(exec.actionType)
                                .toneFont(.sm, weight: .medium)
                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                .lineLimit(1)
                            Spacer()
                            ToneBadge(
                                OntologyViewModel.executionStatusLabel(exec.status),
                                tone: exec.status == "succeeded" ? .success : (exec.status == "pending_approval" ? .warning : .neutral)
                            )
                        }
                        .padding(.horizontal, ToneTokens.Spacing.space4)
                        .padding(.vertical, ToneTokens.Spacing.space3)
                    }
                }
            }
        }
    }

    private func summarizeProperties(_ obj: OntologyObjectInstance) -> String {
        let pairs = obj.properties
            .sorted { $0.key < $1.key }
            .prefix(2)
            .map { key, value in
                "\(viewModel.propertyLabel(for: key, objectTypeID: obj.objectType)): \(TableRecord.formatJSONValue(value))"
            }
        return HumanFormat.joinCalm(pairs)
    }
}

private struct OntologyActionSheet: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let action: OntologyActionTypeDef
    @Bindable var viewModel: OntologyViewModel

    var body: some View {
        ToneSheet(
            title: action.localizedTitle,
            onClose: { viewModel.selectedAction = nil }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    if let desc = ResilientDecode.nonBlank(action.description) {
                        Text(desc)
                            .toneFont(.sm, weight: .regular)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                    }

                    if let error = viewModel.actionError {
                        ToneHumanErrorView(error: error)
                    }

                    if let result = viewModel.actionResult {
                        if result.isPendingApproval {
                            ToneInlineBanner(
                                title: "已提交审批",
                                message: "该操作触发人工审批流程，审批通过后将自动执行。",
                                tone: .warning,
                                actionTitle: "查看审批"
                            ) {
                                viewModel.openApproval(id: result.approvalID)
                            }
                        } else {
                            ToneInlineBanner(
                                title: OntologyViewModel.executionStatusLabel(result.status),
                                message: result.status == "dry_run" ? "预演校验通过，可以正式执行。" : "操作已提交完成。",
                                tone: .success
                            )
                        }
                    }

                    ForEach(action.parameters) { param in
                        let binding = Binding<String>(
                            get: { viewModel.actionParameterDrafts[param.name] ?? "" },
                            set: { viewModel.actionParameterDrafts[param.name] = $0 }
                        )
                        ToneTextField(
                            label: param.required ? "\(param.localizedLabel)（必填）" : param.localizedLabel,
                            placeholder: param.description ?? "请输入\(param.localizedLabel)",
                            text: binding
                        )
                    }

                    HStack(spacing: ToneTokens.Spacing.space2) {
                        ToneButton(
                            "预演校验",
                            variant: .secondary,
                            isLoading: viewModel.isExecutingAction,
                            fullWidth: true,
                            accessibilityIdentifier: "ontology_action_dry_run_btn"
                        ) {
                            Task { await viewModel.executeSelectedAction(dryRun: true) }
                        }

                        ToneButton(
                            action.alwaysRequiresApproval ? "提交审批执行" : "立即执行",
                            variant: .primary,
                            isLoading: viewModel.isExecutingAction,
                            fullWidth: true,
                            accessibilityIdentifier: "ontology_action_execute_btn"
                        ) {
                            Task { await viewModel.executeSelectedAction(dryRun: false) }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }
}
