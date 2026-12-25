import Charts
import FDBCore
import SwiftUI
import ToneUI

/// Native renderer for all 9 canonical Tone UI L3 chart types:
/// - Apple Swift Charts (`LineArea`, `Bar`, `Combo`, `Donut`, `Heatmap`)
/// - SwiftUI `Canvas` / `Shape` (`Funnel`, `MatrixHeatmap`, `RadialGauge`, `BreakdownBar`)
public struct ToneChartView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let spec: ToneIRChartSpec
    private let title: String?

    public init(spec: ToneIRChartSpec, title: String? = nil) {
        self.spec = spec
        self.title = title
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            if let title, !title.isEmpty {
                Text(title)
                    .toneFont(.base, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
            }

            if spec.data.isEmpty {
                emptyChartPlaceholder
            } else if let chartType = spec.resolvedChartType {
                chartBody(for: chartType)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(accessibilitySummary(for: chartType))
            } else {
                ToneInlineBanner(
                    title: "暂不支持此图表类型",
                    message: "当前版本无法展示该图表，请更新应用或在网页端查看。",
                    tone: .warning
                )
            }
        }
    }

    @ViewBuilder
    private func chartBody(for chartType: ToneIRChartType) -> some View {
        switch chartType {
        case .lineArea:
            ToneLineAreaChart(points: spec.data)
        case .bar:
            ToneBarChart(points: spec.data)
        case .combo:
            ToneComboChart(points: spec.data)
        case .donut:
            ToneDonutChart(points: spec.data)
        case .heatmap:
            ToneHeatmapChart(points: spec.data)
        case .funnel:
            ToneFunnelChart(points: spec.data)
        case .matrixHeatmap:
            ToneMatrixHeatmapChart(points: spec.data)
        case .radialGauge:
            ToneRadialGaugeChart(points: spec.data)
        case .breakdownBar:
            ToneBreakdownBarChart(points: spec.data)
        }
    }

    private var emptyChartPlaceholder: some View {
        VStack(spacing: ToneTokens.Spacing.space2) {
            Image(systemName: "chart.bar")
                .font(.system(size: ToneTokens.TouchTargets.iconLg, weight: .regular))
                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                .accessibilityHidden(true)
            Text("暂无可展示的图表数据")
                .toneFont(.caption, weight: .regular)
                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
        }
        .frame(maxWidth: .infinity, minHeight: 140)
        .background(theme.colors.bgSubtle.color(for: colorScheme))
        .toneClipped(.md)
        .overlay(
            RoundedRectangle(cornerRadius: ToneTokens.Radii.md, style: .continuous)
                .strokeBorder(
                    theme.colors.border.color(for: colorScheme),
                    style: StrokeStyle(lineWidth: 1.0, dash: [5, 4])
                )
        )
    }

    private func accessibilitySummary(for chartType: ToneIRChartType) -> String {
        let heading = title ?? chartType.rawValue
        let preview = spec.data.prefix(4).map { "\($0.label) \(ToneChartFormatting.number($0.value))" }.joined(separator: "，")
        return "\(heading)，共 \(spec.data.count) 项数据：\(preview)"
    }
}

// MARK: - Indexed Chart Datum & Helpers

private struct IndexedChartDatum: Identifiable {
    let id: Int
    let label: String
    let value: Double
    let secondary: Double?
    let row: String?
    let col: String?
}

private enum ToneChartFormatting {
    static func number(_ value: Double) -> String {
        if abs(value) >= 1_000_000 {
            return String(format: "%.1fM", value / 1_000_000)
        }
        if abs(value) >= 10_000 {
            return String(format: "%.1fK", value / 1_000)
        }
        if value.rounded() == value {
            return String(format: "%.0f", value)
        }
        return String(format: "%.1f", value)
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.0f%%", min(max(ratio * 100.0, 0.0), 100.0))
    }

    static func indexed(_ points: [ToneIRChartPoint]) -> [IndexedChartDatum] {
        points.enumerated().map { idx, pt in
            IndexedChartDatum(
                id: idx,
                label: pt.label,
                value: pt.value,
                secondary: pt.secondary,
                row: pt.row,
                col: pt.col
            )
        }
    }

    static func sequentialColor(
        for value: Double,
        minVal: Double,
        maxVal: Double,
        palette: ToneColorPalette,
        colorScheme: ColorScheme
    ) -> Color {
        let seq = palette.chartSequential
        guard !seq.isEmpty else { return palette.chart1.color(for: colorScheme) }
        let span = max(maxVal - minVal, 0.0001)
        let normalized = min(max((value - minVal) / span, 0.0), 1.0)
        let bucket = min(Int((normalized * Double(seq.count)).rounded(.down)), seq.count - 1)
        return seq[max(bucket, 0)].color(for: colorScheme)
    }

    static func seriesColor(
        at index: Int,
        palette: ToneColorPalette,
        colorScheme: ColorScheme
    ) -> Color {
        let series = palette.chartSeries
        guard !series.isEmpty else { return palette.chart1.color(for: colorScheme) }
        return series[index % series.count].color(for: colorScheme)
    }
}

// MARK: - 1. LineArea (Swift Charts: LineMark + AreaMark)

private struct ToneLineAreaChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let strokeColor = theme.colors.chart1.color(for: colorScheme)
        let areaFill = LinearGradient(
            colors: [strokeColor.opacity(0.14), strokeColor.opacity(0.0)],
            startPoint: .top,
            endPoint: .bottom
        )

        Chart(data) { item in
            AreaMark(
                x: .value("类别", item.label),
                y: .value("数值", item.value)
            )
            .interpolationMethod(.monotone)
            .foregroundStyle(areaFill)

            LineMark(
                x: .value("类别", item.label),
                y: .value("数值", item.value)
            )
            .interpolationMethod(.monotone)
            .lineStyle(StrokeStyle(lineWidth: 2.0, lineCap: .round))
            .foregroundStyle(strokeColor)

            PointMark(
                x: .value("类别", item.label),
                y: .value("数值", item.value)
            )
            .symbolSize(24)
            .foregroundStyle(strokeColor)
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(theme.colors.borderSubtle.color(for: colorScheme))
                AxisValueLabel()
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
            }
        }
        .chartXAxis {
            AxisMarks { _ in
                AxisValueLabel()
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
            }
        }
        .frame(height: 196)
    }
}

// MARK: - 2. Bar (Swift Charts: BarMark)

private struct ToneBarChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let barColor = theme.colors.chart1.color(for: colorScheme)

        Chart(data) { item in
            BarMark(
                x: .value("类别", item.label),
                y: .value("数值", item.value)
            )
            .foregroundStyle(barColor)
            .clipShape(RoundedRectangle(cornerRadius: 4.0, style: .continuous))
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(theme.colors.borderSubtle.color(for: colorScheme))
                AxisValueLabel()
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
            }
        }
        .chartXAxis {
            AxisMarks { _ in
                AxisValueLabel()
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
            }
        }
        .frame(height: 196)
    }
}

// MARK: - 3. Combo (Swift Charts: BarMark + LineMark)

private struct ToneComboChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let primaryMax = max(data.map(\.value).max() ?? 1.0, 1.0)
        let secondaryValues = data.compactMap(\.secondary)
        let secondaryMax = max(secondaryValues.max() ?? 1.0, 0.0001)
        let barColor = theme.colors.chart2.color(for: colorScheme)
        let lineColor = theme.colors.chart4.color(for: colorScheme)

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            HStack(spacing: ToneTokens.Spacing.space4) {
                legendSwatch(color: barColor, label: "主指标")
                if !secondaryValues.isEmpty {
                    legendSwatch(color: lineColor, label: "比率趋势")
                }
            }

            Chart(data) { item in
                BarMark(
                    x: .value("类别", item.label),
                    y: .value("主指标", item.value)
                )
                .foregroundStyle(barColor)
                .clipShape(RoundedRectangle(cornerRadius: 4.0, style: .continuous))

                if let sec = item.secondary {
                    let scaled = (sec / secondaryMax) * primaryMax
                    LineMark(
                        x: .value("类别", item.label),
                        y: .value("比率趋势", scaled)
                    )
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    .foregroundStyle(lineColor)

                    PointMark(
                        x: .value("类别", item.label),
                        y: .value("比率趋势", scaled)
                    )
                    .symbolSize(24)
                    .foregroundStyle(lineColor)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(theme.colors.borderSubtle.color(for: colorScheme))
                    AxisValueLabel()
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
            .frame(height: 196)
        }
    }

    private func legendSwatch(color: Color, label: String) -> some View {
        HStack(spacing: ToneTokens.Spacing.space1_5) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label)
                .toneFont(.xs, weight: .medium)
                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
        }
    }
}

// MARK: - 4. Donut (Swift Charts: SectorMark(innerRadius: .ratio(0.62)))

private struct ToneDonutChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let total = max(data.reduce(0.0) { $0 + max($1.value, 0.0) }, 0.0001)

        VStack(spacing: ToneTokens.Spacing.space4) {
            ZStack {
                Chart(data) { item in
                    SectorMark(
                        angle: .value("数值", max(item.value, 0.0)),
                        innerRadius: .ratio(0.62),
                        angularInset: 1.5
                    )
                    .foregroundStyle(
                        ToneChartFormatting.seriesColor(
                            at: item.id,
                            palette: theme.colors,
                            colorScheme: colorScheme
                        )
                    )
                }
                .frame(height: 184)

                VStack(spacing: ToneTokens.Spacing.space0_5) {
                    Text(ToneChartFormatting.number(total))
                        .toneFont(.xl, weight: .semibold, monospacedDigits: true)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    Text("总计")
                        .toneFont(.xs, weight: .medium)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }

            VStack(spacing: ToneTokens.Spacing.space2) {
                ForEach(data) { item in
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Circle()
                            .fill(
                                ToneChartFormatting.seriesColor(
                                    at: item.id,
                                    palette: theme.colors,
                                    colorScheme: colorScheme
                                )
                            )
                            .frame(width: 8, height: 8)
                        Text(item.label)
                            .toneFont(.sm, weight: .medium)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        Spacer()
                        Text(ToneChartFormatting.number(item.value))
                            .toneFont(.sm, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                        Text(ToneChartFormatting.percent(max(item.value, 0.0) / total))
                            .toneFont(.xs, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .frame(minWidth: 40, alignment: .trailing)
                    }
                }
            }
        }
    }
}

// MARK: - 5. Heatmap (Swift Charts: RectangleMark)

private struct ToneHeatmapChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let minVal = data.map(\.value).min() ?? 0.0
        let maxVal = data.map(\.value).max() ?? 1.0

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            Chart(data) { item in
                RectangleMark(
                    x: .value("时间", item.label),
                    y: .value("强度", "活跃")
                )
                .foregroundStyle(
                    ToneChartFormatting.sequentialColor(
                        for: item.value,
                        minVal: minVal,
                        maxVal: maxVal,
                        palette: theme.colors,
                        colorScheme: colorScheme
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 4.0, style: .continuous))
            }
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks { _ in
                    AxisValueLabel()
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            }
            .frame(height: 88)

            HStack(spacing: ToneTokens.Spacing.space1_5) {
                Text("低")
                    .toneFont(.xs, weight: .regular)
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                ForEach(0..<theme.colors.chartSequential.count, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 2.0, style: .continuous)
                        .fill(theme.colors.chartSequential[idx].color(for: colorScheme))
                        .frame(width: 14, height: 10)
                }
                Text("高")
                    .toneFont(.xs, weight: .regular)
                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
            }
        }
    }
}

// MARK: - 6. Funnel (SwiftUI Canvas)

private struct ToneFunnelChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let peak = max(data.map(\.value).max() ?? 1.0, 0.0001)
        let stageColors = data.map {
            ToneChartFormatting.seriesColor(at: $0.id, palette: theme.colors, colorScheme: colorScheme)
        }

        VStack(spacing: ToneTokens.Spacing.space2) {
            Canvas { context, size in
                let count = data.count
                guard count > 0 else { return }
                let gap: CGFloat = 4.0
                let rowHeight = max((size.height - gap * CGFloat(max(count - 1, 0))) / CGFloat(count), 18.0)

                for idx in 0..<count {
                    let topRatio = CGFloat(min(max(data[idx].value / peak, 0.16), 1.0))
                    let nextValue = idx + 1 < count ? data[idx + 1].value : data[idx].value * 0.82
                    let bottomRatio = CGFloat(min(max(nextValue / peak, 0.14), 1.0))

                    let y0 = CGFloat(idx) * (rowHeight + gap)
                    let y1 = y0 + rowHeight
                    let topWidth = size.width * topRatio
                    let bottomWidth = size.width * bottomRatio
                    let topX = (size.width - topWidth) / 2.0
                    let bottomX = (size.width - bottomWidth) / 2.0

                    var path = Path()
                    path.move(to: CGPoint(x: topX, y: y0))
                    path.addLine(to: CGPoint(x: topX + topWidth, y: y0))
                    path.addLine(to: CGPoint(x: bottomX + bottomWidth, y: y1))
                    path.addLine(to: CGPoint(x: bottomX, y: y1))
                    path.closeSubpath()

                    context.fill(path, with: .color(stageColors[idx]))
                }
            }
            .frame(height: CGFloat(max(data.count, 1)) * 34.0)

            VStack(spacing: ToneTokens.Spacing.space1_5) {
                ForEach(data) { item in
                    let conversion = item.value / peak
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Circle()
                            .fill(stageColors[item.id])
                            .frame(width: 8, height: 8)
                        Text(item.label)
                            .toneFont(.sm, weight: .medium)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        Spacer()
                        Text(ToneChartFormatting.number(item.value))
                            .toneFont(.sm, weight: .semibold, monospacedDigits: true)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        Text(ToneChartFormatting.percent(conversion))
                            .toneFont(.xs, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .frame(minWidth: 42, alignment: .trailing)
                    }
                }
            }
        }
    }
}

// MARK: - 7. MatrixHeatmap (SwiftUI Canvas + Headers)

private struct ToneMatrixHeatmapChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let rows = orderedUnique(points.map { $0.row ?? $0.label })
        let cols = orderedUnique(points.map { $0.col ?? "值" })
        let minVal = points.map(\.value).min() ?? 0.0
        let maxVal = points.map(\.value).max() ?? 1.0
        let lookup = Dictionary(
            points.map { ("\($0.row ?? $0.label)|\($0.col ?? "值")", $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )
        let cellColors: [[Color]] = rows.map { row in
            cols.map { col in
                if let val = lookup["\(row)|\(col)"] {
                    return ToneChartFormatting.sequentialColor(
                        for: val,
                        minVal: minVal,
                        maxVal: maxVal,
                        palette: theme.colors,
                        colorScheme: colorScheme
                    )
                }
                return theme.colors.bgSubtle.color(for: colorScheme)
            }
        }
        let cellHeight: CGFloat = 36.0
        let cellWidth: CGFloat = 76.0
        let gap: CGFloat = 4.0

        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                HStack(spacing: gap) {
                    Text("")
                        .frame(width: 68, alignment: .leading)
                    ForEach(cols, id: \.self) { col in
                        Text(col)
                            .toneFont(.xs, weight: .medium)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .frame(width: cellWidth, alignment: .center)
                            .lineLimit(1)
                    }
                }

                HStack(alignment: .top, spacing: gap) {
                    VStack(alignment: .leading, spacing: gap) {
                        ForEach(rows, id: \.self) { row in
                            Text(row)
                                .toneFont(.xs, weight: .medium)
                                .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                .frame(width: 68, height: cellHeight, alignment: .leading)
                                .lineLimit(1)
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        Canvas { context, _ in
                            for (rIdx, rowColors) in cellColors.enumerated() {
                                for (cIdx, color) in rowColors.enumerated() {
                                    let rect = CGRect(
                                        x: CGFloat(cIdx) * (cellWidth + gap),
                                        y: CGFloat(rIdx) * (cellHeight + gap),
                                        width: cellWidth,
                                        height: cellHeight
                                    )
                                    let path = Path(roundedRect: rect, cornerRadius: 6.0, style: .continuous)
                                    context.fill(path, with: .color(color))
                                }
                            }
                        }
                        .frame(
                            width: CGFloat(max(cols.count, 1)) * (cellWidth + gap) - gap,
                            height: CGFloat(max(rows.count, 1)) * (cellHeight + gap) - gap
                        )

                        VStack(spacing: gap) {
                            ForEach(rows, id: \.self) { row in
                                HStack(spacing: gap) {
                                    ForEach(cols, id: \.self) { col in
                                        let text = lookup["\(row)|\(col)"].map(ToneChartFormatting.number) ?? "—"
                                        Text(text)
                                            .toneFont(.xs, weight: .semibold, monospacedDigits: true)
                                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                            .frame(width: cellWidth, height: cellHeight)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func orderedUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for value in values where !seen.contains(value) {
            seen.insert(value)
            result.append(value)
        }
        return result
    }
}

// MARK: - 8. RadialGauge (SwiftUI Canvas)

private struct ToneRadialGaugeChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let primaryVal = max(points.first?.value ?? 0.0, 0.0)
        let sumTotal = points.reduce(0.0) { $0 + max($1.value, 0.0) }
        let denominator = sumTotal > 0.0 ? max(sumTotal, 100.0) : 100.0
        let ratio = min(max(primaryVal / denominator, 0.0), 1.0)
        let primaryLabel = points.first?.label ?? "进度"
        let trackColor = theme.colors.border.color(for: colorScheme)
        let activeColor = ratio >= 0.85
            ? theme.colors.chart4.color(for: colorScheme)
            : theme.colors.chart5.color(for: colorScheme)

        VStack(spacing: ToneTokens.Spacing.space2) {
            ZStack {
                Canvas { context, size in
                    let lineWidth: CGFloat = 12.0
                    let radius = min(size.width, size.height) / 2.0 - lineWidth
                    let center = CGPoint(x: size.width / 2.0, y: size.height / 2.0 + 10.0)
                    let startAngle = Angle.degrees(135)
                    let endAngle = Angle.degrees(405)
                    let sweepAngle = Angle.degrees(135.0 + 270.0 * ratio)

                    var trackPath = Path()
                    trackPath.addArc(
                        center: center,
                        radius: radius,
                        startAngle: startAngle,
                        endAngle: endAngle,
                        clockwise: false
                    )
                    context.stroke(
                        trackPath,
                        with: .color(trackColor),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )

                    var progressPath = Path()
                    progressPath.addArc(
                        center: center,
                        radius: radius,
                        startAngle: startAngle,
                        endAngle: sweepAngle,
                        clockwise: false
                    )
                    context.stroke(
                        progressPath,
                        with: .color(activeColor),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                }
                .frame(height: 168)

                VStack(spacing: ToneTokens.Spacing.space0_5) {
                    Text(ToneChartFormatting.percent(ratio))
                        .toneFont(.display2xl, weight: .semibold, monospacedDigits: true)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    Text(primaryLabel)
                        .toneFont(.xs, weight: .medium)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
                .padding(.top, ToneTokens.Spacing.space3)
            }
        }
    }
}

// MARK: - 9. BreakdownBar (SwiftUI Canvas)

private struct ToneBreakdownBarChart: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let points: [ToneIRChartPoint]

    var body: some View {
        let data = ToneChartFormatting.indexed(points)
        let total = max(data.reduce(0.0) { $0 + max($1.value, 0.0) }, 0.0001)
        let segmentColors = data.map {
            ToneChartFormatting.seriesColor(at: $0.id, palette: theme.colors, colorScheme: colorScheme)
        }

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            Canvas { context, size in
                let gap: CGFloat = 2.0
                let totalGap = gap * CGFloat(max(data.count - 1, 0))
                let usableWidth = max(size.width - totalGap, 1.0)
                var xCursor: CGFloat = 0.0

                for (idx, item) in data.enumerated() {
                    let fraction = CGFloat(max(item.value, 0.0) / total)
                    let segWidth = max(usableWidth * fraction, 2.0)
                    let rect = CGRect(x: xCursor, y: 0, width: segWidth, height: size.height)
                    let path = Path(roundedRect: rect, cornerRadius: size.height / 2.0, style: .continuous)
                    context.fill(path, with: .color(segmentColors[idx]))
                    xCursor += segWidth + gap
                }
            }
            .frame(height: 10.0)

            VStack(spacing: ToneTokens.Spacing.space2) {
                ForEach(data) { item in
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        Circle()
                            .fill(segmentColors[item.id])
                            .frame(width: 8, height: 8)
                        Text(item.label)
                            .toneFont(.sm, weight: .medium)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                        Spacer()
                        Text(ToneChartFormatting.number(item.value))
                            .toneFont(.sm, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                        Text(ToneChartFormatting.percent(max(item.value, 0.0) / total))
                            .toneFont(.xs, weight: .medium, monospacedDigits: true)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .frame(minWidth: 40, alignment: .trailing)
                    }
                }
            }
        }
    }
}
