import FDBCore
import SwiftUI
import ToneUI

// MARK: - 10. FormBlock (L0 <= 4 fields + ToneL2Disclosure for advanced, >= 16pt inputs)

struct ToneFormBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let block: ToneIRBlock
    let callbacks: ToneIRCallbacks

    @State private var textValues: [String: String] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var dateValues: [String: Date] = [:]
    @State private var fieldErrors: [String: String] = [:]

    var body: some View {
        let fields = block.binding?.formFields ?? []
        let primaryFields = Array(fields.prefix(4))
        let advancedFields = fields.count > 4 ? Array(fields.dropFirst(4)) : []

        ToneCard {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                if let title = block.title, !title.isEmpty {
                    Text(title)
                        .toneFont(.base, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                }

                if fields.isEmpty {
                    ToneEmptyState(systemImage: "doc.text", title: "暂无可填写的表单项")
                } else {
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.fieldGap) {
                        ForEach(primaryFields, id: \.fieldKey) { field in
                            formFieldView(field)
                        }
                    }

                    if !advancedFields.isEmpty {
                        ToneL2Disclosure(title: "更多填写项") {
                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.fieldGap) {
                                ForEach(advancedFields, id: \.fieldKey) { field in
                                    formFieldView(field)
                                }
                            }
                        }
                    }

                    ToneButton(
                        block.action?.submitLabel ?? "提交表单",
                        variant: .primary,
                        fullWidth: true
                    ) {
                        submitForm(fields: fields)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func formFieldView(_ field: ToneIRFormField) -> some View {
        let fieldType = field.type.lowercased()
        let errorText = fieldErrors[field.fieldKey]

        switch fieldType {
        case "checkbox":
            Toggle(isOn: boolBinding(for: field)) {
                Text(field.label)
                    .toneFont(.base, weight: .regular)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
            }
            .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)

        case "select":
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1_5) {
                Text(field.required ? "\(field.label) *" : field.label)
                    .toneFont(.sm, weight: .medium)
                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))

                Menu {
                    ForEach(field.options, id: \.value) { opt in
                        Button(opt.label) {
                            textValues[field.fieldKey] = opt.value
                            fieldErrors.removeValue(forKey: field.fieldKey)
                        }
                    }
                } label: {
                    HStack {
                        Text(selectedOptionLabel(for: field))
                            .font(ToneTypography.inputFont)
                            .foregroundStyle(
                                (textValues[field.fieldKey]?.isEmpty ?? true)
                                    ? theme.colors.inkFaint.color(for: colorScheme)
                                    : theme.colors.ink.color(for: colorScheme)
                            )
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    }
                    .padding(.horizontal, ToneTokens.Spacing.space3)
                    .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)
                    .background(theme.colors.bgInput.color(for: colorScheme))
                    .toneClipped(.md)
                    .toneBorder(
                        errorText == nil
                            ? theme.colors.borderControl.color(for: colorScheme)
                            : theme.colors.danger.color(for: colorScheme),
                        radius: ToneTokens.Radii.md,
                        lineWidth: 1.0
                    )
                }

                if let errorText {
                    Text(errorText)
                        .toneFont(.xs, weight: .medium)
                        .foregroundStyle(theme.colors.dangerInk.color(for: colorScheme))
                }
            }

        case "date":
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1_5) {
                DatePicker(
                    field.required ? "\(field.label) *" : field.label,
                    selection: dateBinding(for: field),
                    displayedComponents: [.date]
                )
                .font(ToneTypography.inputFont)
                .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)
            }

        case "textarea":
            ToneTextField(
                label: field.required ? "\(field.label) *" : field.label,
                placeholder: field.placeholder ?? "",
                text: textBinding(for: field),
                errorMessage: errorText,
                isMultiline: true
            )

        default:
            ToneTextField(
                label: field.required ? "\(field.label) *" : field.label,
                placeholder: field.placeholder ?? "",
                text: textBinding(for: field),
                errorMessage: errorText
            )
        }
    }

    private func textBinding(for field: ToneIRFormField) -> Binding<String> {
        Binding(
            get: { textValues[field.fieldKey] ?? field.defaultValue?.displayString ?? "" },
            set: { newValue in
                textValues[field.fieldKey] = newValue
                fieldErrors.removeValue(forKey: field.fieldKey)
            }
        )
    }

    private func boolBinding(for field: ToneIRFormField) -> Binding<Bool> {
        Binding(
            get: { boolValues[field.fieldKey] ?? field.defaultValue?.boolValue ?? false },
            set: { newValue in
                boolValues[field.fieldKey] = newValue
            }
        )
    }

    private func dateBinding(for field: ToneIRFormField) -> Binding<Date> {
        Binding(
            get: { dateValues[field.fieldKey] ?? Date() },
            set: { newValue in
                dateValues[field.fieldKey] = newValue
            }
        )
    }

    private func selectedOptionLabel(for field: ToneIRFormField) -> String {
        let current = textValues[field.fieldKey] ?? field.defaultValue?.displayString ?? ""
        if let matched = field.options.first(where: { $0.value == current }) {
            return matched.label
        }
        return field.placeholder ?? "请选择"
    }

    private func submitForm(fields: [ToneIRFormField]) {
        var nextErrors: [String: String] = [:]
        var payload: [String: String] = [:]
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withFullDate]

        for field in fields {
            let fieldType = field.type.lowercased()
            switch fieldType {
            case "checkbox":
                let val = boolValues[field.fieldKey] ?? field.defaultValue?.boolValue ?? false
                payload[field.fieldKey] = val ? "true" : "false"
            case "date":
                let val = dateValues[field.fieldKey] ?? Date()
                payload[field.fieldKey] = dateFormatter.string(from: val)
            default:
                let val = (textValues[field.fieldKey] ?? field.defaultValue?.displayString ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if field.required && val.isEmpty {
                    nextErrors[field.fieldKey] = "请填写\(field.label)"
                } else {
                    payload[field.fieldKey] = val
                }
            }
        }

        fieldErrors = nextErrors
        guard nextErrors.isEmpty else { return }
        callbacks.onFormSubmit(block.id ?? "form", block.action?.actionURI, payload)
    }
}

// MARK: - 11. DiffReviewBlock (strikethrough before -> after, neutral hairline)

struct ToneDiffReviewBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let block: ToneIRBlock

    var body: some View {
        ToneCard(elevation: .elevated) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                if let title = block.title, !title.isEmpty {
                    Text(title)
                        .toneFont(.base, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                }

                if block.items.isEmpty {
                    Text("暂无变更对比")
                        .toneFont(.caption, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(block.items.enumerated()), id: \.offset) { idx, item in
                            let label = item["label"]?.displayString ?? item["field_key"]?.displayString ?? "变更项"
                            let before = item["before"]?.displayString ?? "—"
                            let after = item["after"]?.displayString ?? "—"

                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                                Text(label)
                                    .toneFont(.xs, weight: .medium)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))

                                HStack(spacing: ToneTokens.Spacing.space2) {
                                    Text(before)
                                        .toneFont(.sm, weight: .regular, monospacedDigits: true)
                                        .strikethrough(true, color: theme.colors.inkMuted.color(for: colorScheme))
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))

                                    Image(systemName: "arrow.right")
                                        .font(.system(size: ToneTokens.TouchTargets.iconXs, weight: .medium))
                                        .foregroundStyle(theme.colors.inkFaint.color(for: colorScheme))
                                        .accessibilityHidden(true)

                                    Text(after)
                                        .toneFont(.sm, weight: .semibold, monospacedDigits: true)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                }
                            }
                            .padding(.vertical, ToneTokens.Spacing.rowPaddingY)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("\(label)，由 \(before) 变更为 \(after)")

                            if idx < block.items.count - 1 {
                                ToneDivider(subtle: true)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 12. ApprovalActionCard (`bgElevated`, single Primary Approve + Danger Outline Reject + server-authoritative status)

struct ToneApprovalActionCardBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let block: ToneIRBlock
    let callbacks: ToneIRCallbacks

    @State private var noteText: String = ""
    @State private var feedbackTrigger: Int = 0

    var body: some View {
        let allowNote = block.props?["allow_note"]?.boolValue ?? true
        let riskTone = riskBadgeTone(block.riskLevel)
        let serverStatus = block.props?["status"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "pending"

        ToneCard(elevation: .elevated) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                HStack(alignment: .top, spacing: ToneTokens.Spacing.space2) {
                    Text(block.title ?? "待审批操作")
                        .toneFont(.lg, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    Spacer(minLength: ToneTokens.Spacing.space2)
                    if let riskLevel = block.riskLevel, !riskLevel.isEmpty {
                        ToneBadge(riskLevel.uppercased(), tone: riskTone)
                    }
                }

                if !block.parameters.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(block.parameters.enumerated()), id: \.offset) { idx, param in
                            HStack(spacing: ToneTokens.Spacing.space2) {
                                Text(param.label)
                                    .toneFont(.sm, weight: .medium)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                Spacer()
                                Text(param.value)
                                    .toneFont(.sm, weight: .semibold, monospacedDigits: true)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                            }
                            .padding(.vertical, ToneTokens.Spacing.space2)
                            if idx < block.parameters.count - 1 {
                                ToneDivider(subtle: true)
                            }
                        }
                    }
                }

                switch serverStatus {
                case "approved":
                    ToneInlineBanner(title: "该审批已批准", tone: .success)

                case "rejected", "denied":
                    ToneInlineBanner(title: "该审批已拒绝", tone: .danger)

                case "expired", "cancelled", "canceled":
                    ToneInlineBanner(title: "该审批已关闭", tone: .neutral)

                default:
                    if allowNote {
                        ToneTextField(
                            label: "审批备注（可选）",
                            placeholder: "补充审批理由或限制条件",
                            text: $noteText
                        )
                    }

                    HStack(spacing: ToneTokens.Spacing.space3) {
                        ToneButton("批准操作", variant: .primary, fullWidth: true) {
                            feedbackTrigger += 1
                            let cleanedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                            callbacks.onApprove(
                                block.id ?? "approval",
                                block.action?.actionURI,
                                cleanedNote.isEmpty ? nil : cleanedNote
                            )
                        }

                        ToneButton("拒绝操作", variant: .dangerOutline, fullWidth: true) {
                            feedbackTrigger += 1
                            let cleanedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                            callbacks.onReject(
                                block.id ?? "approval",
                                block.action?.actionURI,
                                cleanedNote.isEmpty ? nil : cleanedNote
                            )
                        }
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: feedbackTrigger)
    }

    private func riskBadgeTone(_ level: String?) -> ToneSemanticTone {
        switch level?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "L3", "HIGH", "CRITICAL":
            return .danger
        case "L2", "MEDIUM":
            return .warning
        case "L1", "LOW":
            return .info
        default:
            return .neutral
        }
    }
}

// MARK: - 13. ExportDocButton

struct ToneExportDocButtonBlockView: View {
    let block: ToneIRBlock
    let callbacks: ToneIRCallbacks

    @State private var isExporting: Bool = false
    @State private var didRequestExport: Bool = false

    var body: some View {
        let format = (block.action?.format ?? "pdf").uppercased()
        let paperSize = block.action?.paperSize ?? "A4"

        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            ToneButton(
                block.title ?? "导出文档",
                systemImage: "square.and.arrow.up",
                variant: .secondary,
                isLoading: isExporting,
                fullWidth: true
            ) {
                isExporting = true
                callbacks.onExport(block.id ?? "export", format.lowercased(), paperSize)
                isExporting = false
                didRequestExport = true
            }

            if didRequestExport {
                ToneInlineBanner(
                    title: "已发起 \(format)（\(paperSize)）导出",
                    tone: .info
                )
            }
        }
    }
}

// MARK: - 14. RunAgentButton (width-locked running indicator)

struct ToneRunAgentButtonBlockView: View {
    let block: ToneIRBlock
    let callbacks: ToneIRCallbacks

    @State private var isRunning: Bool = false
    @State private var didTrigger: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
            ToneButton(
                block.title ?? "运行智能分析",
                systemImage: "sparkles",
                variant: .primary,
                isLoading: isRunning,
                fullWidth: true
            ) {
                isRunning = true
                let uri = block.action?.actionURI ?? block.action?.target ?? ""
                var params: [String: String] = [:]
                if let rawParams = block.action?.params {
                    for (k, v) in rawParams {
                        params[k] = v.displayString
                    }
                }
                callbacks.onAction(uri, params)
                isRunning = false
                didTrigger = true
            }

            if didTrigger {
                ToneInlineBanner(
                    title: "已派发执行任务",
                    tone: .ai
                )
            }
        }
    }
}
