import FDBCore
import SwiftUI
import ToneIR
import ToneUI

/// Pure Tone UI v1.3 HITL approval queue and detail view.
/// Feedback banners are positioned cleanly below `ToneHeaderBar` outside `ScrollView`.
public struct ApprovalsRootView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let viewModel: ApprovalsViewModel?
    private let initialApprovalID: String?
    private let onBackFromDeepLink: (() -> Void)?

    public init(
        viewModel: ApprovalsViewModel? = nil,
        initialApprovalID: String? = nil,
        onBackFromDeepLink: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.initialApprovalID = initialApprovalID
        self.onBackFromDeepLink = onBackFromDeepLink
    }

    public var body: some View {
        if let viewModel {
            ApprovalsContentView(
                viewModel: viewModel,
                initialApprovalID: initialApprovalID,
                onBackFromDeepLink: onBackFromDeepLink
            )
        } else {
            VStack(spacing: 0) {
                ToneHeaderBar(title: "审批")
                Spacer()
                ToneEmptyState(
                    systemImage: "checkmark.shield",
                    title: "审批收件箱已就绪",
                    message: "连接工作区后可在此处理待办审批。"
                )
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }
}

private struct ApprovalsContentView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var viewModel: ApprovalsViewModel
    let initialApprovalID: String?
    let onBackFromDeepLink: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            if let approval = viewModel.selectedApproval {
                detailView(approval: approval)
            } else {
                listView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
        .task(id: initialApprovalID) {
            if let initialApprovalID, !initialApprovalID.isEmpty {
                await viewModel.openApprovalDetail(approvalID: initialApprovalID)
            } else if viewModel.items.isEmpty && !viewModel.isLoadingList {
                await viewModel.loadApprovals()
            }
        }
    }

    private var listView: some View {
        VStack(spacing: 0) {
            ToneHeaderBar(
                title: "审批",
                trailing: {
                    ToneIconButton(
                        systemImage: "arrow.clockwise",
                        accessibilityLabel: "刷新审批列表",
                        isDisabled: viewModel.isLoadingList
                    ) {
                        Task { await viewModel.loadApprovals() }
                    }
                }
            )

            // Feedback banner cleanly below ToneHeaderBar (never clipped inside scroll)
            if let feedback = viewModel.feedbackMessage {
                ToneInlineBanner(
                    title: feedback,
                    tone: .success,
                    actionTitle: "知道了"
                ) {
                    viewModel.clearFeedback()
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space3)
            }

            ToneSegmentedControl(
                options: ApprovalFilter.allCases,
                selection: Binding(
                    get: { viewModel.filter },
                    set: { next in
                        Task { await viewModel.selectFilter(next) }
                    }
                ),
                title: \.title
            )
            .padding(.horizontal, ToneTokens.Spacing.space4)
            .padding(.vertical, ToneTokens.Spacing.space3)

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    if viewModel.isOffline {
                        ToneInlineBanner(
                            title: "当前处于离线模式",
                            message: "可查看缓存的审批内容；批准或拒绝操作需在联网状态下完成。",
                            tone: .neutral
                        )
                    }

                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            Task { await viewModel.loadApprovals() }
                        }
                    }

                    if viewModel.isLoadingList && viewModel.items.isEmpty {
                        ToneCard {
                            HStack(spacing: ToneTokens.Spacing.space3) {
                                ToneSpinner(size: ToneTokens.TouchTargets.iconMd)
                                Text("正在加载审批列表…")
                                    .toneFont(.sm, weight: .regular)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            }
                        }
                    } else if viewModel.items.isEmpty {
                        ToneCard {
                            ToneEmptyState(
                                systemImage: "checkmark.circle",
                                title: "暂无审批事项",
                                message: viewModel.filter == .pending ? "当前没有待您处理的审批申请。" : "当前筛选条件下没有记录。"
                            )
                        }
                    } else {
                        ForEach(viewModel.items) { item in
                            approvalListCard(item)
                        }
                    }
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.bottom, ToneTokens.Spacing.space5)
            }
            .refreshable {
                await viewModel.loadApprovals()
            }
        }
    }

    private func approvalListCard(_ item: ApprovalItem) -> some View {
        Button {
            Task { await viewModel.openApprovalDetail(approvalID: item.id) }
        } label: {
            ToneCard {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                    HStack(alignment: .top, spacing: ToneTokens.Spacing.space2) {
                        Text(item.title)
                            .toneFont(.base, weight: .semibold)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                            .lineLimit(2)
                        Spacer(minLength: ToneTokens.Spacing.space2)
                        ToneBadge(riskLabel(item.riskLevel), tone: riskTone(item.riskLevel))
                    }

                    if !item.contextSummary.isEmpty {
                        Text(item.contextSummary)
                            .toneFont(.caption, weight: .regular)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                            .lineLimit(2)
                    }

                    HStack(spacing: ToneTokens.Spacing.space2) {
                        if let requester = item.requestedByName, !requester.isEmpty {
                            Text(requester)
                                .toneFont(.xs, weight: .medium)
                                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        }
                        Spacer()
                        let timeText = HumanFormat.relativeTime(from: item.createdAt)
                        if !timeText.isEmpty {
                            Text(timeText)
                                .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                .foregroundStyle(theme.colors.inkFaint.color(for: colorScheme))
                        }
                    }
                }
            }
        }
        .buttonStyle(TonePressButtonStyle(pressedScale: ToneMotion.pressScaleCard))
    }

    private func detailView(approval: ApprovalItem) -> some View {
        VStack(spacing: 0) {
            ToneHeaderBar(
                title: "审批详情",
                leading: {
                    ToneIconButton(
                        systemImage: "chevron.left",
                        accessibilityLabel: "返回审批列表"
                    ) {
                        viewModel.closeDetail()
                        onBackFromDeepLink?()
                    }
                }
            )

            // Feedback banner cleanly below ToneHeaderBar (never clipped inside scroll)
            if let feedback = viewModel.feedbackMessage {
                ToneInlineBanner(
                    title: feedback,
                    tone: .success,
                    actionTitle: "知道了"
                ) {
                    viewModel.clearFeedback()
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space3)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.sectionGap) {
                    if let error = viewModel.error {
                        ToneHumanErrorView(error: error) {
                            viewModel.clearError()
                        }
                    }

                    ToneCard(elevation: .elevated) {
                        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                            HStack(alignment: .top, spacing: ToneTokens.Spacing.space2) {
                                Text(approval.title)
                                    .toneFont(.lg, weight: .semibold)
                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                Spacer()
                                ToneBadge(statusLabel(approval.status), tone: statusTone(approval.status))
                            }

                            if !approval.contextSummary.isEmpty {
                                Text(approval.contextSummary)
                                    .toneFont(.base, weight: .regular)
                                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                            }

                            HStack(spacing: ToneTokens.Spacing.space2) {
                                ToneBadge(riskLabel(approval.riskLevel), tone: riskTone(approval.riskLevel))
                                if let requester = approval.requestedByName, !requester.isEmpty {
                                    Text("发起人：\(requester)")
                                        .toneFont(.xs, weight: .regular)
                                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                }
                            }

                            if !approval.parameters.isEmpty {
                                ToneDivider(subtle: true)
                                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space2) {
                                    ForEach(approval.parameters.keys.sorted(), id: \.self) { key in
                                        if let value = approval.parameters[key] {
                                            HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                                                Text(HumanFormat.approvalParameterLabel(key))
                                                    .toneFont(.xs, weight: .medium)
                                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                                Spacer()
                                                Text(value)
                                                    .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                                    .multilineTextAlignment(.trailing)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if approval.status == .pending {
                        ToneCard {
                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                                ToneTextField(
                                    label: "审批备注（选填）",
                                    placeholder: "填写审批说明或拒绝原因",
                                    text: $viewModel.decisionNote,
                                    isMultiline: true,
                                    isDisabled: viewModel.isSubmittingDecision
                                )

                                HStack(spacing: ToneTokens.Spacing.space3) {
                                    ToneButton(
                                        "拒绝",
                                        variant: .dangerOutline,
                                        isDisabled: viewModel.isSubmittingDecision || viewModel.isOffline,
                                        fullWidth: true,
                                        accessibilityIdentifier: "approval_reject_btn"
                                    ) {
                                        Task { await viewModel.requestDecision(.reject) }
                                    }

                                    ToneButton(
                                        "批准",
                                        variant: .primary,
                                        isLoading: viewModel.isSubmittingDecision,
                                        isDisabled: viewModel.isOffline,
                                        fullWidth: true,
                                        accessibilityIdentifier: "approval_approve_btn"
                                    ) {
                                        Task { await viewModel.requestDecision(.approve) }
                                    }
                                }
                            }
                        }
                    }

                    timelineSection
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.vertical, ToneTokens.Spacing.space4)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var timelineSection: some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            Text("流转记录")
                .toneFont(.lg, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

            if viewModel.isLoadingDetail && viewModel.timeline.isEmpty {
                ToneCard {
                    HStack(spacing: ToneTokens.Spacing.space2) {
                        ToneSpinner(size: ToneTokens.TouchTargets.iconSm)
                        Text("正在加载流转记录…")
                            .toneFont(.xs, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                    }
                }
            } else if viewModel.timeline.isEmpty {
                ToneCard {
                    Text("暂无更多流转记录。")
                        .toneFont(.caption, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                }
            } else {
                ToneCard {
                    VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                        ForEach(Array(viewModel.timeline.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 {
                                ToneDivider(subtle: true)
                            }
                            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1) {
                                HStack {
                                    Text(entry.humanAction)
                                        .toneFont(.sm, weight: .semibold)
                                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                    Spacer()
                                    let timeText = HumanFormat.relativeTime(from: entry.createdAt)
                                    if !timeText.isEmpty {
                                        Text(timeText)
                                            .toneFont(.xs, weight: .regular, monospacedDigits: true)
                                            .foregroundStyle(theme.colors.inkFaint.color(for: colorScheme))
                                    }
                                }
                                Text(entry.actorName)
                                    .toneFont(.xs, weight: .regular)
                                    .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                                if let note = entry.note, !note.isEmpty {
                                    Text(note)
                                        .toneFont(.caption, weight: .regular)
                                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func riskLabel(_ level: ApprovalRiskLevel) -> String {
        switch level {
        case .l0: return "低风险"
        case .l1: return "常规风险"
        case .l2: return "中等风险"
        case .l3: return "高风险"
        }
    }

    private func riskTone(_ level: ApprovalRiskLevel) -> ToneSemanticTone {
        switch level {
        case .l0: return .neutral
        case .l1: return .info
        case .l2: return .warning
        case .l3: return .danger
        }
    }

    private func statusLabel(_ status: ApprovalStatus) -> String {
        switch status {
        case .pending: return "待处理"
        case .approved: return "已批准"
        case .rejected: return "已拒绝"
        case .cancelled: return "已撤销"
        case .expired: return "已过期"
        }
    }

    private func statusTone(_ status: ApprovalStatus) -> ToneSemanticTone {
        switch status {
        case .pending: return .warning
        case .approved: return .success
        case .rejected: return .danger
        case .cancelled, .expired: return .neutral
        }
    }
}
