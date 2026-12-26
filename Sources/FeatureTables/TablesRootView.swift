import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 Multi-Dimensional Tables explorer supporting mobile Card view &
/// compact horizontally scrollable Grid view, search/sort controls, record detail sheet,
/// and quick record creation.
public struct TablesRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: TablesViewModel?
    private let initialSpaceSlug: String?
    private let initialTableID: String?
    private let onNavigateBack: (() -> Void)?

    public init(
        viewModel: TablesViewModel? = nil,
        initialSpaceSlug: String? = nil,
        initialTableID: String? = nil,
        onNavigateBack: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.initialSpaceSlug = initialSpaceSlug
        self.initialTableID = initialTableID
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        if let viewModel {
            TablesContentView(
                viewModel: viewModel,
                initialSpaceSlug: initialSpaceSlug,
                initialTableID: initialTableID,
                onNavigateBack: onNavigateBack
            )
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "多维表")
                Spacer()
                ToneEmptyState(
                    systemImage: "tablecells",
                    title: "多维表已就绪",
                    message: "连接工作区后可按卡片或紧凑表格浏览并录入业务记录。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct TablesContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: TablesViewModel
    let initialSpaceSlug: String?
    let initialTableID: String?
    let onNavigateBack: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            ToneHeaderBar(
                title: viewModel.pane == .detail ? (viewModel.activeSchema?.table.name ?? "多维表") : "多维表",
                subtitle: viewModel.pane == .detail ? "共 \(viewModel.totalRecords) 条记录" : nil,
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
                    HStack(spacing: ToneTokens.Spacing.space1) {
                        if viewModel.pane == .detail {
                            ToneIconButton(
                                systemImage: "plus",
                                accessibilityLabel: "新建记录"
                            ) {
                                viewModel.presentCreateSheet()
                            }
                        }
                        ToneIconButton(
                            systemImage: "arrow.clockwise",
                            accessibilityLabel: "刷新",
                            isDisabled: viewModel.isLoading
                        ) {
                            Task {
                                if viewModel.pane == .detail {
                                    await viewModel.refreshRecords()
                                } else {
                                    await viewModel.loadTables(spaceSlug: viewModel.selectedSpaceSlug)
                                }
                            }
                        }
                    }
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            viewModel.clearError()
                            Task {
                                if viewModel.pane == .detail {
                                    await viewModel.refreshRecords()
                                } else {
                                    await viewModel.loadTables(spaceSlug: viewModel.selectedSpaceSlug)
                                }
                            }
                        }
                    }

                    switch viewModel.pane {
                    case .list:
                        tablesListContent
                    case .detail:
                        tableDetailContent
                    }
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.vertical, ToneTokens.Spacing.space4)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
        .task(id: "\(initialSpaceSlug ?? "")::\(initialTableID ?? "")") {
            if viewModel.tables.isEmpty && !viewModel.isLoading {
                await viewModel.loadTables(spaceSlug: initialSpaceSlug, initialTableID: initialTableID)
            }
        }
        .sheet(item: $viewModel.selectedRecord) { record in
            TableRecordDetailSheet(
                record: record,
                title: viewModel.primaryDisplayTitle(for: record),
                fields: viewModel.orderedFields,
                onClose: { viewModel.selectedRecord = nil }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $viewModel.isCreateSheetPresented) {
            TableCreateRecordSheet(viewModel: viewModel)
                .presentationDetents([.large])
        }
    }

    @ViewBuilder
    private var tablesListContent: some View {
        if !viewModel.spaces.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ToneChip("全部空间", isSelected: viewModel.selectedSpaceSlug == nil) {
                        Task { await viewModel.loadTables(spaceSlug: nil) }
                    }
                    ForEach(viewModel.spaces) { space in
                        ToneChip(
                            space.name.isEmpty ? space.slug : space.name,
                            isSelected: viewModel.selectedSpaceSlug == space.slug
                        ) {
                            Task { await viewModel.loadTables(spaceSlug: space.slug) }
                        }
                    }
                }
            }
        }

        if viewModel.isLoading && viewModel.tables.isEmpty {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在加载多维表…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if viewModel.tables.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "tablecells",
                    title: "暂无多维表",
                    message: "当前空间还没有创建业务数据表。"
                )
            }
        } else {
            ToneCard(padding: 0) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(viewModel.tables.enumerated()), id: \.element.id) { index, table in
                        if index > 0 {
                            ToneDivider(subtle: true)
                                .padding(.leading, ToneTokens.Spacing.space4)
                        }
                        Button {
                            Task { await viewModel.openTable(table) }
                        } label: {
                            HStack(spacing: ToneTokens.Spacing.space3) {
                                Image(systemName: "tablecells")
                                    .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .medium))
                                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                    .frame(width: ToneTokens.TouchTargets.iconLg)

                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                                    Text(table.name.isEmpty ? table.slug : table.name)
                                        .toneFont(.base, weight: .medium)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                        .lineLimit(1)

                                    if !table.description.isEmpty {
                                        Text(table.description)
                                            .toneFont(.caption, weight: .regular)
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
                        .accessibilityIdentifier("table_row_\(table.id)")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var tableDetailContent: some View {
        HStack(spacing: ToneTokens.Spacing.space2) {
            ToneSegmentedControl(
                options: TablesDisplayMode.allCases,
                selection: $viewModel.displayMode
            ) { mode in
                mode.title
            }
            Spacer()
        }

        HStack(spacing: ToneTokens.Spacing.space2) {
            ToneTextField(
                placeholder: "筛选当前表记录",
                text: $viewModel.searchQuery,
                accessibilityIdentifier: "tables_search_input"
            )
            .onSubmit {
                Task { await viewModel.refreshRecords() }
            }

            ToneButton("筛选", variant: .secondary) {
                Task { await viewModel.refreshRecords() }
            }
        }

        if !viewModel.orderedFields.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ForEach(viewModel.orderedFields.prefix(6)) { field in
                        let isSorted = viewModel.sortFieldKey == field.fieldKey
                        let suffix = isSorted ? (viewModel.sortDescending ? " ↓" : " ↑") : ""
                        ToneChip("\(field.name)\(suffix)", isSelected: isSorted) {
                            Task { await viewModel.toggleSort(fieldKey: field.fieldKey) }
                        }
                    }
                }
            }
        }

        if viewModel.isLoading && viewModel.records.isEmpty {
            ToneCard {
                HStack(spacing: ToneTokens.Spacing.space3) {
                    ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                    Text("正在加载记录…")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
        } else if viewModel.records.isEmpty {
            ToneCard {
                ToneEmptyState(
                    systemImage: "tray",
                    title: "暂无匹配记录",
                    message: "点击右上角新增一条记录，或调整筛选条件。",
                    actionTitle: "新建记录"
                ) {
                    viewModel.presentCreateSheet()
                }
            }
        } else {
            switch viewModel.displayMode {
            case .cards:
                mobileCardsView
            case .grid:
                mobileCompactGridView
            }

            if viewModel.nextCursor != nil {
                ToneButton(
                    "加载更多",
                    variant: .secondary,
                    isLoading: viewModel.isLoadingMore,
                    fullWidth: true
                ) {
                    Task { await viewModel.loadMoreRecords() }
                }
            }
        }
    }

    private var mobileCardsView: some View {
        LazyVStack(spacing: ToneTokens.Spacing.space3) {
            ForEach(viewModel.records) { record in
                Button {
                    viewModel.selectedRecord = record
                } label: {
                    ToneCard {
                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                            HStack(spacing: ToneTokens.Spacing.space2) {
                                Text(viewModel.primaryDisplayTitle(for: record))
                                    .toneFont(.base, weight: .semibold)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    .lineLimit(1)
                                Spacer()
                                if record.autoNumber > 0 {
                                    ToneBadge("#\(record.autoNumber)", tone: .neutral)
                                }
                            }

                            let previewFields = Array(viewModel.orderedFields.prefix(4))
                            ForEach(previewFields) { field in
                                HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                                    Text(field.name)
                                        .toneFont(.xs, weight: .medium)
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                        .frame(width: 88, alignment: .leading)
                                        .lineLimit(1)
                                    Text(record.formattedValue(for: field))
                                        .toneFont(.sm, weight: .regular, monospacedDigits: true)
                                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
                .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleCard))
                .accessibilityIdentifier("table_card_\(record.id)")
            }
        }
    }

    private var mobileCompactGridView: some View {
        let visibleFields = Array(viewModel.orderedFields.prefix(8))
        return ToneCard(padding: 0) {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(visibleFields) { field in
                            Text(field.name)
                                .toneFont(.xs, weight: .semibold)
                                .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                .lineLimit(1)
                                .padding(.horizontal, ToneTokens.Spacing.space3)
                                .padding(.vertical, ToneTokens.Spacing.space2)
                                .frame(width: 132, alignment: .leading)
                        }
                    }
                    .background(theme.colors.bgSubtle.color(for: colorScheme))

                    ToneDivider()

                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(viewModel.records.enumerated()), id: \.element.id) { index, record in
                            if index > 0 {
                                ToneDivider(subtle: true)
                            }
                            Button {
                                viewModel.selectedRecord = record
                            } label: {
                                HStack(spacing: 0) {
                                    ForEach(visibleFields) { field in
                                        Text(record.formattedValue(for: field))
                                            .toneFont(.sm, weight: .regular, monospacedDigits: true)
                                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                            .lineLimit(1)
                                            .padding(.horizontal, ToneTokens.Spacing.space3)
                                            .padding(.vertical, ToneTokens.Spacing.space3)
                                            .frame(
                                                minWidth: 132,
                                                maxWidth: 132,
                                                minHeight: ToneTokens.TouchTargets.iosMinPt,
                                                alignment: .leading
                                            )
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

private struct TableRecordDetailSheet: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let record: TableRecord
    let title: String
    let fields: [TableField]
    let onClose: () -> Void

    var body: some View {
        ToneSheet(title: title, onClose: onClose) {
            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    if record.autoNumber > 0 {
                        ToneBadge("编号 #\(record.autoNumber)", tone: .neutral)
                    }

                    ForEach(fields) { field in
                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                            Text(field.name)
                                .toneFont(.xs, weight: .medium)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            Text(record.formattedValue(for: field))
                                .toneFont(.base, weight: .regular, monospacedDigits: true)
                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                .textSelection(.enabled)
                        }
                        ToneDivider(subtle: true)
                    }
                }
            }
        }
    }
}

private struct TableCreateRecordSheet: View {
    @Bindable var viewModel: TablesViewModel

    var body: some View {
        ToneSheet(
            title: "新建记录",
            onClose: { viewModel.isCreateSheetPresented = false }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    if let error = viewModel.createRecordError {
                        ToneHumanErrorView(error: error)
                    }

                    let primaryFields = Array(viewModel.editableFields.prefix(4))
                    let advancedFields = Array(viewModel.editableFields.dropFirst(4))

                    ForEach(primaryFields) { field in
                        fieldInput(for: field)
                    }

                    if !advancedFields.isEmpty {
                        ToneL2Disclosure(title: "更多字段（\(advancedFields.count) 项）") {
                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                                ForEach(advancedFields) { field in
                                    fieldInput(for: field)
                                }
                            }
                        }
                    }

                    ToneButton(
                        "保存记录",
                        variant: .primary,
                        isLoading: viewModel.isSavingRecord,
                        fullWidth: true,
                        accessibilityIdentifier: "tables_save_record_btn"
                    ) {
                        Task { await viewModel.submitNewRecord() }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func fieldInput(for field: TableField) -> some View {
        let binding = Binding<String>(
            get: { viewModel.draftFieldValues[field.fieldKey] ?? "" },
            set: { viewModel.draftFieldValues[field.fieldKey] = $0 }
        )
        return ToneTextField(
            label: field.name,
            placeholder: field.selectChoices.isEmpty ? "请输入\(field.name)" : field.selectChoices.joined(separator: " / "),
            text: binding,
            isMultiline: field.type.lowercased() == "long_text"
        )
    }
}
