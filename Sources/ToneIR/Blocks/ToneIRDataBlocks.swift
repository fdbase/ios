import FDBCore
import SwiftUI
import ToneUI

// MARK: - 5. MetricStrip (`.monospacedDigit()` KPI grid)

struct ToneMetricStripBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let block: ToneIRBlock

    var body: some View {
        let entries = resolvedMetrics()
        let columns = entries.count <= 1
            ? [GridItem(.flexible())]
            : [
                GridItem(.flexible(), spacing: ToneTokens.Spacing.space3),
                GridItem(.flexible(), spacing: ToneTokens.Spacing.space3),
            ]

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            if let title = block.title, !title.isEmpty {
                Text(title)
                    .toneFont(.base, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
            }

            if entries.isEmpty {
                ToneEmptyState(systemImage: "chart.line.uptrend.xyaxis", title: "暂无指标数据")
            } else {
                LazyVGrid(columns: columns, spacing: ToneTokens.Spacing.space3) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        ToneCard(padding: ToneTokens.Spacing.space4, radius: ToneTokens.Radii.md) {
                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                                Text(entry.label)
                                    .toneFont(.xs, weight: .medium)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                    .lineLimit(1)

                                Text(entry.value)
                                    .toneFont(.xlPlus, weight: .semibold, monospacedDigits: true)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)

                                if let delta = entry.delta, !delta.isEmpty {
                                    ToneBadge(delta, tone: deltaTone(for: delta))
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private struct MetricEntry {
        let label: String
        let value: String
        let delta: String?
    }

    private func resolvedMetrics() -> [MetricEntry] {
        if !block.items.isEmpty {
            return block.items.map { item in
                MetricEntry(
                    label: item["label"]?.displayString ?? "指标",
                    value: item["value"]?.displayString ?? "—",
                    delta: item["delta"]?.displayString
                )
            }
        }
        if let metrics = block.binding?.metrics, !metrics.isEmpty {
            return metrics.map { spec in
                MetricEntry(label: spec.label, value: "—", delta: nil)
            }
        }
        return []
    }

    private func deltaTone(for delta: String) -> ToneSemanticTone {
        if delta.hasPrefix("+") { return .success }
        if delta.hasPrefix("-") { return .danger }
        return .neutral
    }
}

// MARK: - 6. ChartBlock

struct ToneChartBlockView: View {
    let block: ToneIRBlock

    var body: some View {
        ToneCard {
            if let chart = block.chart {
                ToneChartView(spec: chart, title: block.title)
            } else {
                ToneEmptyState(systemImage: "chart.bar", title: "暂无可展示的图表数据")
            }
        }
    }
}

// MARK: - 7. DataGridBlock (mobile compact cards + toggleable horizontal table)

struct ToneDataGridBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private enum DisplayMode: String, Hashable, Sendable {
        case cards = "卡片"
        case table = "表格"
    }

    let block: ToneIRBlock

    @State private var displayMode: DisplayMode = .cards
    @State private var searchQuery: String = ""

    var body: some View {
        let filteredRows = computeFilteredRows()

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            HStack(alignment: .center, spacing: ToneTokens.Spacing.space2) {
                if let title = block.title, !title.isEmpty {
                    Text(title)
                        .toneFont(.base, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                }
                Spacer(minLength: ToneTokens.Spacing.space2)
                ToneSegmentedControl(
                    options: [DisplayMode.cards, DisplayMode.table],
                    selection: $displayMode
                ) { $0.rawValue }
            }

            if block.rows.count > 2 {
                ToneTextField(
                    placeholder: "搜索记录",
                    text: $searchQuery
                )
            }

            if filteredRows.isEmpty {
                ToneEmptyState(systemImage: "tablecells", title: "暂无匹配的数据记录")
            } else if displayMode == .cards {
                VStack(spacing: ToneTokens.Spacing.space2) {
                    ForEach(Array(filteredRows.enumerated()), id: \.offset) { _, row in
                        compactRecordCard(row: row)
                    }
                }
            } else {
                horizontalTable(rows: filteredRows)
            }
        }
    }

    private func compactRecordCard(row: [AnyJSONValue]) -> some View {
        ToneCard(padding: ToneTokens.Spacing.space4, radius: ToneTokens.Radii.md) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                if let first = row.first {
                    HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                        Text(first.displayString)
                            .toneFont(.base, weight: .semibold, monospacedDigits: true)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        Spacer(minLength: ToneTokens.Spacing.space2)
                        if row.count > 1, let last = row.last {
                            ToneBadge(last.displayString, tone: .neutral)
                        }
                    }
                }

                let detailColumns = Array(block.columns.enumerated()).dropFirst()
                ForEach(Array(detailColumns), id: \.offset) { colIdx, col in
                    if colIdx < row.count && colIdx < row.count - 1 {
                        HStack(spacing: ToneTokens.Spacing.space2) {
                            Text(col.label)
                                .toneFont(.xs, weight: .medium)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            Spacer(minLength: ToneTokens.Spacing.space2)
                            Text(row[colIdx].displayString)
                                .toneFont(.sm, weight: .medium, monospacedDigits: true)
                                .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                        }
                    }
                }
            }
        }
    }

    private func horizontalTable(rows: [[AnyJSONValue]]) -> some View {
        ToneCard(padding: ToneTokens.Spacing.space3, radius: ToneTokens.Radii.md) {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: ToneTokens.Spacing.space3) {
                        ForEach(Array(block.columns.enumerated()), id: \.offset) { _, col in
                            Text(col.label)
                                .toneFont(.xs, weight: .semibold)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                .frame(width: 116, alignment: .leading)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, ToneTokens.Spacing.space2)

                    ToneDivider()

                    ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                        HStack(spacing: ToneTokens.Spacing.space3) {
                            ForEach(Array(block.columns.enumerated()), id: \.offset) { cIdx, _ in
                                let text = cIdx < row.count ? row[cIdx].displayString : "—"
                                Text(text)
                                    .toneFont(.sm, weight: cIdx == 0 ? .medium : .regular, monospacedDigits: true)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    .frame(width: 116, alignment: .leading)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, ToneTokens.Spacing.rowPaddingY)

                        if rIdx < rows.count - 1 {
                            ToneDivider(subtle: true)
                        }
                    }
                }
            }
        }
    }

    private func computeFilteredRows() -> [[AnyJSONValue]] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return block.rows }
        return block.rows.filter { row in
            row.contains { $0.displayString.lowercased().contains(trimmed) }
        }
    }
}

// MARK: - 8. KanbanBlock (horizontal paging lanes)

struct ToneKanbanBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let block: ToneIRBlock

    @State private var activeLaneIndex: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            if let title = block.title, !title.isEmpty {
                Text(title)
                    .toneFont(.base, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
            }

            if block.columns.isEmpty {
                ToneEmptyState(systemImage: "rectangle.split.3x1", title: "暂无看板泳道")
            } else {
                ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: ToneTokens.Spacing.space2) {
                                ForEach(Array(block.columns.enumerated()), id: \.offset) { idx, lane in
                                    ToneChip(lane.label, isSelected: idx == activeLaneIndex) {
                                        ToneMotion.withToneAnimation(.snappy, reduceMotion: reduceMotion) {
                                            activeLaneIndex = idx
                                            proxy.scrollTo(idx, anchor: .leading)
                                        }
                                    }
                                }
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: ToneTokens.Spacing.space3) {
                                ForEach(Array(block.columns.enumerated()), id: \.offset) { idx, lane in
                                    let laneItems = itemsForLane(lane)
                                    ToneCard(padding: ToneTokens.Spacing.space4, radius: ToneTokens.Radii.lg) {
                                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                                            HStack(spacing: ToneTokens.Spacing.space2) {
                                                Text(lane.label)
                                                    .toneFont(.sm, weight: .semibold)
                                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                                Spacer()
                                                if laneItems.count > 1 {
                                                    ToneBadge("\(laneItems.count)", tone: .neutral)
                                                }
                                            }

                                            if laneItems.isEmpty {
                                                Text("当前泳道暂无条目")
                                                    .toneFont(.xs, weight: .regular)
                                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                                    .padding(.vertical, ToneTokens.Spacing.space2)
                                            } else {
                                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                                                    ForEach(Array(laneItems.enumerated()), id: \.offset) { _, item in
                                                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                                                            Text(item["title"]?.displayString ?? item["label"]?.displayString ?? "事项")
                                                                .toneFont(.sm, weight: .medium)
                                                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                                            if let subtitle = item["subtitle"]?.displayString ?? item["value"]?.displayString,
                                                               !subtitle.isEmpty {
                                                                Text(subtitle)
                                                                    .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                                            }
                                                        }
                                                        .padding(ToneTokens.Spacing.space3)
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                        .background(theme.colors.bgSubtle.color(for: colorScheme))
                                                        .toneClipped(.md)
                                                        .toneBorder(theme.colors.border.color(for: colorScheme), radius: ToneTokens.Radii.md, lineWidth: 0.5)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    .frame(width: 280, alignment: .topLeading)
                                    .id(idx)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                    }
                }
            }
        }
    }

    private func itemsForLane(_ lane: ToneIRColumn) -> [[String: AnyJSONValue]] {
        block.items.filter { item in
            let laneRef = item["lane"]?.displayString
                ?? item["column"]?.displayString
                ?? item["status"]?.displayString
                ?? item["field_key"]?.displayString
            return laneRef == lane.fieldKey || laneRef == lane.label
        }
    }
}

// MARK: - 9. FilterBarBlock (scrollable >= 44pt chips)

struct ToneFilterBarBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let block: ToneIRBlock
    let callbacks: ToneIRCallbacks

    @State private var activeFilters: [String: String] = [:]

    var body: some View {
        let filters = resolvedFilters()

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            if let title = block.title, !title.isEmpty {
                Text(title)
                    .toneFont(.sm, weight: .medium)
                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    ForEach(filters, id: \.key) { filter in
                        let isSelected = activeFilters[filter.key] != nil
                        ToneChip(
                            filter.label,
                            systemImage: isSelected ? "checkmark" : "line.3.horizontal.decrease",
                            isSelected: isSelected
                        ) {
                            if isSelected {
                                activeFilters.removeValue(forKey: filter.key)
                            } else {
                                activeFilters[filter.key] = filter.label
                            }
                            callbacks.onFilterChange(block.id ?? "filter_bar", activeFilters)
                        }
                    }
                }
            }
        }
    }

    private struct FilterOption {
        let key: String
        let label: String
    }

    private func resolvedFilters() -> [FilterOption] {
        if !block.items.isEmpty {
            return block.items.enumerated().map { idx, item in
                let key = item["field_key"]?.displayString ?? "filter_\(idx)"
                let label = item["label"]?.displayString ?? key
                return FilterOption(key: key, label: label)
            }
        }
        return (block.binding?.filterFields ?? []).map { fk in
            FilterOption(key: fk, label: fk)
        }
    }
}
