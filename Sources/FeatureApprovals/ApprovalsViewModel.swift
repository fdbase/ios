import FDBCore
import Foundation

public enum ApprovalFilter: String, Sendable, CaseIterable, Hashable {
    case pending
    case approved
    case rejected
    case all

    public var title: String {
        switch self {
        case .pending: return "待处理"
        case .approved: return "已批准"
        case .rejected: return "已拒绝"
        case .all: return "全部"
        }
    }

    public var wireStatus: String? {
        self == .all ? nil : rawValue
    }
}

@Observable
@MainActor
public final class ApprovalsViewModel {
    public var filter: ApprovalFilter = .pending
    public var items: [ApprovalItem] = []
    public var selectedApproval: ApprovalItem?
    public var timeline: [ApprovalTimelineEntry] = []
    public var decisionNote: String = ""
    public var requireBiometricConfirmation: Bool = false

    public var isLoadingList: Bool = false
    public var isLoadingDetail: Bool = false
    public var isSubmittingDecision: Bool = false
    public var isOffline: Bool = false
    public var feedbackMessage: String?
    public var error: HumanError?

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let offlineCacheStore: any OfflineCacheStoreProtocol
    private let biometricAuth: (any BiometricAuthProtocol)?
    private let idempotencyKeyGenerator: @Sendable () -> String
    private let onPendingCountChanged: (@MainActor (Int) -> Void)?
    private let onSessionExpired: (@MainActor () -> Void)?

    public init(
        endpoint: ServerEndpoint,
        apiClient: any FDBAPIClientProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        biometricAuth: (any BiometricAuthProtocol)? = nil,
        idempotencyKeyGenerator: @escaping @Sendable () -> String = { UUID().uuidString },
        onPendingCountChanged: (@MainActor (Int) -> Void)? = nil,
        onSessionExpired: (@MainActor () -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.apiClient = apiClient
        self.offlineCacheStore = offlineCacheStore
        self.biometricAuth = biometricAuth
        self.idempotencyKeyGenerator = idempotencyKeyGenerator
        self.onPendingCountChanged = onPendingCountChanged
        self.onSessionExpired = onSessionExpired
    }

    public func loadApprovals(filter targetFilter: ApprovalFilter? = nil) async {
        let activeFilter = targetFilter ?? filter
        filter = activeFilter
        isLoadingList = true
        error = nil

        do {
            let fetched = try await apiClient.listApprovals(
                endpoint: endpoint,
                status: activeFilter.wireStatus,
                spaceSlug: nil,
                limit: nil,
                offset: nil
            )
            if activeFilter == .pending || activeFilter == .all {
                try? await offlineCacheStore.cacheApprovals(fetched, for: endpoint.serverID)
            }
            let pendingCount = activeFilter == .pending
                ? fetched.count
                : fetched.filter { $0.status == .pending }.count
            items = fetched
            isLoadingList = false
            isOffline = false
            error = nil
            if activeFilter == .pending || activeFilter == .all {
                onPendingCountChanged?(pendingCount)
            }
        } catch {
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                isLoadingList = false
                self.error = presented
                onSessionExpired?()
                return
            }
            let cached = (try? await offlineCacheStore.readApprovals(for: endpoint.serverID)) ?? []
            let filtered: [ApprovalItem]
            switch activeFilter {
            case .pending:
                filtered = cached.filter { $0.status == .pending }
            case .approved:
                filtered = cached.filter { $0.status == .approved }
            case .rejected:
                filtered = cached.filter { $0.status == .rejected }
            case .all:
                filtered = cached
            }
            let treatAsOffline = presented.recoveryAction == .checkNetwork || !cached.isEmpty
            items = filtered
            isLoadingList = false
            isOffline = treatAsOffline
            self.error = cached.isEmpty ? presented : nil
        }
    }

    public func selectFilter(_ newFilter: ApprovalFilter) async {
        if newFilter == filter && !items.isEmpty { return }
        await loadApprovals(filter: newFilter)
    }

    public func openApprovalDetail(approvalID: String) async {
        let cachedItem = items.first { $0.id == approvalID }
        selectedApproval = cachedItem ?? selectedApproval
        timeline = []
        decisionNote = ""
        isLoadingDetail = true
        feedbackMessage = nil
        error = nil

        let currentEndpoint = endpoint
        let client = apiClient

        async let detailFetch: Result<ApprovalItem, any Error> = {
            do {
                return .success(try await client.fetchApproval(endpoint: currentEndpoint, approvalID: approvalID))
            } catch {
                return .failure(error)
            }
        }()

        async let timelineFetch: [ApprovalTimelineEntry] = {
            (try? await client.fetchApprovalTimeline(endpoint: currentEndpoint, approvalID: approvalID)) ?? []
        }()

        let detailResult = await detailFetch
        let fetchedTimeline = await timelineFetch

        switch detailResult {
        case let .success(approval):
            selectedApproval = approval
            timeline = fetchedTimeline
            isLoadingDetail = false
            isOffline = false
            error = nil

        case let .failure(err):
            let presented = HumanError.present(anyError: err)
            if presented.recoveryAction == .signInAgain {
                isLoadingDetail = false
                error = presented
                onSessionExpired?()
                return
            }
            isLoadingDetail = false
            isOffline = cachedItem != nil || presented.recoveryAction == .checkNetwork
            error = cachedItem != nil ? nil : presented
        }
    }

    public func closeDetail() {
        selectedApproval = nil
        timeline = []
        decisionNote = ""
        feedbackMessage = nil
        error = nil
    }

    /// Executes an online-only HITL approval decision with optional Face ID / Touch ID check
    /// and a fresh UUID `Idempotency-Key` header. Never performs fake offline optimistic approval.
    public func requestDecision(_ action: ApprovalDecisionAction) async {
        guard let approval = selectedApproval, !isSubmittingDecision else { return }

        if isOffline {
            error = HumanError(
                title: "离线状态下无法审批拍板",
                message: "为保障决策一致性与审计安全，审批操作需在联网状态下完成。",
                recoveryAction: .checkNetwork,
                diagnostic: "offline_approval_blocked"
            )
            return
        }

        guard approval.status == .pending else { return }

        let needsBiometric = requireBiometricConfirmation || approval.riskLevel == .l3
        if needsBiometric, let biometricAuth {
            let actionLabel = action == .approve ? "批准" : "拒绝"
            do {
                let verified = try await biometricAuth.authenticate(reason: "确认\(actionLabel)：\(approval.title)")
                if !verified {
                    return
                }
            } catch {
                return
            }
        }

        await submitDecision(action)
    }

    public func submitDecision(_ action: ApprovalDecisionAction) async {
        guard let approval = selectedApproval, !isOffline, !isSubmittingDecision else { return }

        let idempotencyKey = idempotencyKeyGenerator()
        let trimmedNote = decisionNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let noteValue = trimmedNote.isEmpty ? nil : trimmedNote
        let decision = ApprovalDecision(
            decision: action,
            note: noteValue,
            reason: action == .reject ? noteValue : nil
        )

        isSubmittingDecision = true
        error = nil
        feedbackMessage = nil

        do {
            let response = try await apiClient.decideApproval(
                endpoint: endpoint,
                approvalID: approval.id,
                decision: decision,
                idempotencyKey: idempotencyKey
            )
            let resolvedStatus = response.approval?.status
                ?? response.status
                ?? (action == .approve ? .approved : .rejected)

            let updatedApproval = response.approval ?? ApprovalItem(
                id: approval.id,
                title: approval.title,
                contextSummary: approval.contextSummary,
                riskLevel: approval.riskLevel,
                status: resolvedStatus,
                requestedByName: approval.requestedByName,
                spaceSlug: approval.spaceSlug,
                actionURI: approval.actionURI,
                scope: approval.scope,
                parameters: approval.parameters,
                payload: approval.payload,
                createdAt: approval.createdAt,
                expiresAt: approval.expiresAt
            )

            let refreshedTimeline = (try? await apiClient.fetchApprovalTimeline(
                endpoint: endpoint,
                approvalID: approval.id
            )) ?? timeline

            var updatedItems = items.map { $0.id == approval.id ? updatedApproval : $0 }
            if filter == .pending {
                updatedItems = updatedItems.filter { $0.status == .pending }
            }
            try? await offlineCacheStore.cacheApprovals(updatedItems, for: endpoint.serverID)

            let pendingCount = updatedItems.filter { $0.status == .pending }.count
            items = updatedItems
            selectedApproval = updatedApproval
            timeline = refreshedTimeline
            decisionNote = ""
            isSubmittingDecision = false
            feedbackMessage = action == .approve ? "已批准该项申请" : "已拒绝该项申请"
            error = nil
            onPendingCountChanged?(pendingCount)
        } catch {
            let presented = HumanError.present(anyError: error)
            isSubmittingDecision = false
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func clearError() {
        error = nil
    }

    public func clearFeedback() {
        feedbackMessage = nil
    }
}
