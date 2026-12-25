import FDBCore
import Foundation
import ToneIR

public struct HubNativeWidgetItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { slot.id }
    public let slot: UIManifestSlot
    public let document: ToneIRDocument

    public init(slot: UIManifestSlot, document: ToneIRDocument) {
        self.slot = slot
        self.document = document
    }
}

public struct HubFallbackCardItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { slot.id }
    public let slot: UIManifestSlot
    public let fallback: MobileFallbackPolicy
    public let safeEntryURL: String?

    public init(slot: UIManifestSlot, fallback: MobileFallbackPolicy, safeEntryURL: String?) {
        self.slot = slot
        self.fallback = fallback
        self.safeEntryURL = safeEntryURL
    }
}

@Observable
@MainActor
public final class HubViewModel {
    private static let hubSlots: Set<String> = [
        "nav.workspace",
        "hub.contextProvider",
        "view.route",
    ]

    public var workspaceName: String
    public var userDisplayName: String = ""
    public var pendingApprovalsCount: Int = 0
    public var conversations: [ConversationSummary] = []
    public var spaces: [SpaceSummary] = []
    public var nativeWidgets: [HubNativeWidgetItem] = []
    public var fallbackCards: [HubFallbackCardItem] = []

    public var isLoading: Bool = false
    public var isCreatingConversation: Bool = false
    public var isChatAvailable: Bool = false
    public var isOffline: Bool = false
    public var error: HumanError?

    public var lastOpenedConversationID: String?

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let offlineCacheStore: any OfflineCacheStoreProtocol
    private let fallbackWorkspaceName: String
    private let onOpenConversation: (@MainActor (String) -> Void)?
    private let onOpenApprovals: (@MainActor () -> Void)?
    private let onOpenSpace: (@MainActor (String) -> Void)?
    private let onOpenDeepLink: (@MainActor (String) -> Void)?
    private let onOpenExternalURL: (@MainActor (String) -> Void)?
    private let onBrandUpdated: (@MainActor (BrandConfig) -> Void)?
    private let onPendingApprovalsCountChanged: (@MainActor (Int) -> Void)?
    private let onSessionExpired: (@MainActor () -> Void)?

    private var lastBootstrapETag: String?

    public init(
        endpoint: ServerEndpoint,
        apiClient: any FDBAPIClientProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        fallbackWorkspaceName: String = "",
        onOpenConversation: (@MainActor (String) -> Void)? = nil,
        onOpenApprovals: (@MainActor () -> Void)? = nil,
        onOpenSpace: (@MainActor (String) -> Void)? = nil,
        onOpenDeepLink: (@MainActor (String) -> Void)? = nil,
        onOpenExternalURL: (@MainActor (String) -> Void)? = nil,
        onBrandUpdated: (@MainActor (BrandConfig) -> Void)? = nil,
        onPendingApprovalsCountChanged: (@MainActor (Int) -> Void)? = nil,
        onSessionExpired: (@MainActor () -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.apiClient = apiClient
        self.offlineCacheStore = offlineCacheStore
        self.fallbackWorkspaceName = fallbackWorkspaceName
        self.workspaceName = fallbackWorkspaceName
        self.onOpenConversation = onOpenConversation
        self.onOpenApprovals = onOpenApprovals
        self.onOpenSpace = onOpenSpace
        self.onOpenDeepLink = onOpenDeepLink
        self.onOpenExternalURL = onOpenExternalURL
        self.onBrandUpdated = onBrandUpdated
        self.onPendingApprovalsCountChanged = onPendingApprovalsCountChanged
        self.onSessionExpired = onSessionExpired
    }

    public func load() async {
        isLoading = true
        error = nil

        let currentETag = lastBootstrapETag
        let currentEndpoint = endpoint
        let client = apiClient

        let bootstrapResult: Result<CachedResponse<ShellBootstrap>, any Error>
        do {
            bootstrapResult = .success(
                try await client.fetchShellBootstrap(endpoint: currentEndpoint, ifNoneMatch: currentETag)
            )
        } catch {
            bootstrapResult = .failure(error)
        }

        switch bootstrapResult {
        case let .success(cached):
            if let etag = cached.etag {
                lastBootstrapETag = etag
            }

            if let bootstrap = cached.value {
                try? await offlineCacheStore.cacheSpaces(bootstrap.spaces, for: endpoint.serverID)
                try? await offlineCacheStore.cacheBrand(bootstrap.brand, etag: cached.etag, for: endpoint.serverID)
                let (widgets, fallbacks) = Self.resolveHubManifestSlots(bootstrap.uiManifest)
                let resolvedName = Self.firstNonEmpty([
                    bootstrap.me?.org?.name,
                    bootstrap.brand.brandNameZh,
                    bootstrap.brand.brandName,
                    fallbackWorkspaceName,
                ]) ?? "工作区"

                let chatSupported = bootstrap.uiManifest.isWorkspaceHubChatAvailable(
                    additionalCapabilities: bootstrap.capabilities
                )
                let (resolvedChatAvailable, resolvedConversations) = await loadConversationsIfAvailable(
                    chatSupported: chatSupported
                )

                workspaceName = resolvedName
                userDisplayName = bootstrap.me?.user.displayName ?? ""
                pendingApprovalsCount = bootstrap.pendingApprovalsCount
                isChatAvailable = resolvedChatAvailable
                conversations = resolvedConversations
                spaces = bootstrap.spaces
                nativeWidgets = widgets
                fallbackCards = fallbacks
                isLoading = false
                isOffline = false
                error = nil

                onBrandUpdated?(bootstrap.brand)
                onPendingApprovalsCountChanged?(bootstrap.pendingApprovalsCount)
            } else {
                // 304 Not Modified: keep current workspace data and refresh conversations only if chat plugin is active.
                let (resolvedChatAvailable, resolvedConversations) = await loadConversationsIfAvailable(
                    chatSupported: isChatAvailable
                )
                isChatAvailable = resolvedChatAvailable
                conversations = resolvedConversations
                isLoading = false
                isOffline = false
                error = nil
            }

        case let .failure(err):
            let presented = HumanError.present(anyError: err)
            if presented.recoveryAction == .signInAgain {
                isLoading = false
                error = presented
                onSessionExpired?()
                return
            }
            await loadOfflineFallback(networkError: presented)
        }
    }

    public func createNewConversation(title: String? = nil) async {
        guard !isCreatingConversation else { return }
        guard isChatAvailable else {
            error = HumanError.present(.pluginUnavailable(slug: FDBExtensionSlugs.workspaceHubChat))
            return
        }
        isCreatingConversation = true
        error = nil

        do {
            let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : "新对话"
            let created = try await apiClient.createConversation(
                endpoint: endpoint,
                request: CreateConversationRequest(title: resolvedTitle)
            )
            let updatedList = [created] + conversations.filter { $0.id != created.id }
            try? await offlineCacheStore.cacheConversations(updatedList, for: endpoint.serverID)
            conversations = updatedList
            isCreatingConversation = false
            error = nil
            lastOpenedConversationID = created.id
            onOpenConversation?(created.id)
        } catch {
            isCreatingConversation = false
            if case .pluginUnavailable = error as? FDBAppError {
                isChatAvailable = false
                conversations = []
            }
            let presented = HumanError.present(anyError: error)
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func openConversation(_ conversationID: String) {
        lastOpenedConversationID = conversationID
        onOpenConversation?(conversationID)
    }

    public func openApprovals() {
        onOpenApprovals?()
    }

    public func openSpace(_ slug: String) {
        onOpenSpace?(slug)
    }

    public func openDeepLink(_ uri: String) {
        onOpenDeepLink?(uri)
    }

    public func openExternalURL(_ url: String) {
        onOpenExternalURL?(url)
    }

    public func clearError() {
        error = nil
    }

    // MARK: - Private Helpers

    private func loadConversationsIfAvailable(
        chatSupported: Bool
    ) async -> (Bool, [ConversationSummary]) {
        guard chatSupported else {
            return (false, [])
        }
        do {
            let live = try await apiClient.listConversations(
                endpoint: endpoint,
                spaceSlug: nil,
                limit: 30,
                offset: nil
            )
            try? await offlineCacheStore.cacheConversations(live, for: endpoint.serverID)
            return (true, live)
        } catch let appError as FDBAppError {
            if case .pluginUnavailable = appError {
                return (false, [])
            }
            let cached = (try? await offlineCacheStore.readConversations(for: endpoint.serverID)) ?? []
            return (true, cached)
        } catch {
            let cached = (try? await offlineCacheStore.readConversations(for: endpoint.serverID)) ?? []
            return (true, cached)
        }
    }

    private func loadOfflineFallback(networkError: HumanError) async {
        let cachedConversations = (try? await offlineCacheStore.readConversations(for: endpoint.serverID)) ?? []
        let cachedSpaces = (try? await offlineCacheStore.readSpaces(for: endpoint.serverID)) ?? []
        let cachedApprovals = (try? await offlineCacheStore.readApprovals(for: endpoint.serverID)) ?? []
        let cachedBrand = try? await offlineCacheStore.readBrand(for: endpoint.serverID)

        let pendingCount = cachedApprovals.filter { $0.status == .pending }.count
        let hasCachedData = !cachedConversations.isEmpty || !cachedSpaces.isEmpty || cachedBrand != nil

        let resolvedName = Self.firstNonEmpty([
            cachedBrand?.brandNameZh,
            cachedBrand?.brandName,
            workspaceName,
            fallbackWorkspaceName,
        ]) ?? "指挥中心"

        workspaceName = resolvedName
        pendingApprovalsCount = pendingCount
        isChatAvailable = isChatAvailable || !cachedConversations.isEmpty
        conversations = cachedConversations
        spaces = cachedSpaces
        isLoading = false
        isOffline = true
        error = hasCachedData ? nil : networkError

        onPendingApprovalsCountChanged?(pendingCount)
    }

    private static func resolveHubManifestSlots(
        _ manifest: UIManifest
    ) -> ([HubNativeWidgetItem], [HubFallbackCardItem]) {
        var widgets: [HubNativeWidgetItem] = []
        var fallbacks: [HubFallbackCardItem] = []

        let sortedSlots = manifest.slots
            .filter { hubSlots.contains($0.slot) }
            .sorted { $0.order < $1.order }

        for slot in sortedSlots {
            switch SlotDegrader.resolve(slot: slot, allowedEntryOrigins: manifest.allowedEntryOrigins) {
            case let .renderNativeL1(resolvedSlot, document):
                widgets.append(HubNativeWidgetItem(slot: resolvedSlot, document: document))
            case let .renderSummaryCard(resolvedSlot, fallback, safeEntryURL):
                fallbacks.append(HubFallbackCardItem(slot: resolvedSlot, fallback: fallback, safeEntryURL: safeEntryURL))
            case .hideSlot, .rejected:
                break
            }
        }
        return (widgets, fallbacks)
    }

    private static func firstNonEmpty(_ candidates: [String?]) -> String? {
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}
