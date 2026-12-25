import FDBCore
import FeatureHub
import Foundation
import Testing

private actor MockHubAPIClient: FDBAPIClientProtocol {
    var bootstrapResult: Result<CachedResponse<ShellBootstrap>, any Error> = .failure(FDBAppError.networkUnavailable())
    var conversationsResult: Result<[ConversationSummary], any Error> = .success([])
    var listConversationsCallCount = 0
    var createConversationCallCount = 0
    var createConversationResult: Result<ConversationSummary, any Error> = .success(
        ConversationSummary(id: "conv_new", title: "新对话")
    )

    func setBootstrapResult(_ result: Result<CachedResponse<ShellBootstrap>, any Error>) {
        bootstrapResult = result
    }

    func setConversationsResult(_ result: Result<[ConversationSummary], any Error>) {
        conversationsResult = result
    }

    func setCreateConversationResult(_ result: Result<ConversationSummary, any Error>) {
        createConversationResult = result
    }

    func fetchHealth(baseURL: String) async throws -> ServerHealthResponse { ServerHealthResponse() }
    func fetchCapabilities(baseURL: String, ifNoneMatch: String?) async throws -> CachedResponse<ServerCapabilities> {
        CachedResponse(value: ServerCapabilities(), etag: nil, notModified: false)
    }
    func fetchShellBootstrap(endpoint: ServerEndpoint, ifNoneMatch: String?) async throws -> CachedResponse<ShellBootstrap> {
        try bootstrapResult.get()
    }
    func fetchBrand(endpoint: ServerEndpoint) async throws -> BrandConfig { BrandConfig() }
    func login(endpoint: ServerEndpoint, request: LoginRequest) async throws -> LoginResponse { LoginResponse() }
    func fetchAuthMe(endpoint: ServerEndpoint) async throws -> ShellAuthMe {
        ShellAuthMe(user: UserProfile(id: "u1", username: "alice"))
    }
    func listAuthSessions(endpoint: ServerEndpoint) async throws -> [SessionInfo] { [] }
    func revokeAuthSession(endpoint: ServerEndpoint, sessionID: String) async throws -> Bool { true }
    func logout(endpoint: ServerEndpoint) async throws -> Bool { true }
    func previewPairCode(baseURL: String, code: String) async throws -> PairCodePreview {
        PairCodePreview(orgName: "", origin: baseURL, username: "", displayName: "", expiresAt: "")
    }
    func redeemPairCode(baseURL: String, request: PairCodeRedeemRequest) async throws -> PairCodeRedeemResponse {
        PairCodeRedeemResponse(result: PairCodeRedeemResult(desktopToken: "", user: UserProfile(id: "u1", username: "a")))
    }
    func listOIDCProviders(baseURL: String) async throws -> [OIDCProvider] { [] }
    func exchangeDesktopOIDCCode(baseURL: String, request: DesktopExchangeRequest) async throws -> LoginResponse { LoginResponse() }
    func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary] { [] }
    func fetchSpaceTree(endpoint: ServerEndpoint, spaceSlug: String, path: String?) async throws -> [FileTreeNode] { [] }
    func fetchSpaceFile(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> FileContent { FileContent() }
    func search(endpoint: ServerEndpoint, query: String, spaceSlug: String?, limit: Int?) async throws -> [SearchHit] { [] }
    func listConversations(endpoint: ServerEndpoint, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ConversationSummary] {
        listConversationsCallCount += 1
        return try conversationsResult.get()
    }
    func createConversation(endpoint: ServerEndpoint, request: CreateConversationRequest) async throws -> ConversationSummary {
        createConversationCallCount += 1
        return try createConversationResult.get()
    }
    func fetchUnreadSummary(endpoint: ServerEndpoint, spaceSlug: String?) async throws -> ConversationUnreadSummary { ConversationUnreadSummary() }
    func listMessages(endpoint: ServerEndpoint, conversationID: String, afterSeq: Int64?, limit: Int?) async throws -> [ChatMessage] { [] }
    func sendMessage(endpoint: ServerEndpoint, conversationID: String, request: SendMessageRequest) async throws -> SendMessageResult { SendMessageResult() }
    func stopConversation(endpoint: ServerEndpoint, conversationID: String) async throws -> Bool { true }
    func markConversationRead(endpoint: ServerEndpoint, conversationID: String, lastReadSeq: Int64) async throws -> Bool { true }
    func listApprovals(endpoint: ServerEndpoint, status: String?, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ApprovalItem] { [] }
    func fetchApprovalCount(endpoint: ServerEndpoint, status: String?, spaceSlug: String?) async throws -> ApprovalCountSummary { ApprovalCountSummary() }
    func fetchApproval(endpoint: ServerEndpoint, approvalID: String) async throws -> ApprovalItem { ApprovalItem(id: approvalID, title: "审批") }
    func fetchApprovalTimeline(endpoint: ServerEndpoint, approvalID: String) async throws -> [ApprovalTimelineEntry] { [] }
    func decideApproval(endpoint: ServerEndpoint, approvalID: String, decision: ApprovalDecision, idempotencyKey: String) async throws -> DecideApprovalResponse { DecideApprovalResponse() }
    func fetchDashboardOverview(endpoint: ServerEndpoint, days: Int?, spaceSlug: String?) async throws -> DashboardOverview { DashboardOverview() }
    func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest { UIManifest() }
}

private actor MockHubOfflineCache: OfflineCacheStoreProtocol {
    var conversations: [ConversationSummary] = []
    var spaces: [SpaceSummary] = []
    var approvals: [ApprovalItem] = []
    var brand: BrandConfig?

    func seed(
        conversations: [ConversationSummary] = [],
        spaces: [SpaceSummary] = [],
        approvals: [ApprovalItem] = [],
        brand: BrandConfig? = nil
    ) {
        self.conversations = conversations
        self.spaces = spaces
        self.approvals = approvals
        self.brand = brand
    }

    func clearServerCache(serverID: String) async throws {}
    func upsertServerProfile(_ profile: ServerProfile) async throws {}
    func listServerProfiles() async throws -> [ServerProfile] { [] }
    func getActiveServerProfile() async throws -> ServerProfile? { nil }
    func setActiveServer(serverID: String) async throws {}
    func removeServerProfile(serverID: String) async throws {}
    func cacheSpaces(_ spaces: [SpaceSummary], for serverID: String) async throws { self.spaces = spaces }
    func readSpaces(for serverID: String) async throws -> [SpaceSummary] { spaces }
    func cacheConversations(_ conversations: [ConversationSummary], for serverID: String) async throws { self.conversations = conversations }
    func readConversations(for serverID: String) async throws -> [ConversationSummary] { conversations }
    func cacheMessages(_ messages: [ChatMessage], conversationID: String, for serverID: String) async throws {}
    func readMessages(conversationID: String, for serverID: String) async throws -> [ChatMessage] { [] }
    func cacheApprovals(_ approvals: [ApprovalItem], for serverID: String) async throws { self.approvals = approvals }
    func readApprovals(for serverID: String) async throws -> [ApprovalItem] { approvals }
    func cacheBrand(_ brand: BrandConfig, etag: String?, for serverID: String) async throws { self.brand = brand }
    func readBrand(for serverID: String) async throws -> BrandConfig? { brand }
    func enqueueOutboxMutation(_ mutation: OutboxMutation) async throws {}
    func listPendingOutboxMutations(for serverID: String) async throws -> [OutboxMutation] { [] }
    func recordOutboxFailure(idempotencyKey: String, lastError: String?) async throws {}
    func removeOutboxMutation(idempotencyKey: String) async throws {}
}

@Suite("FeatureHub ViewModel")
struct FeatureHubTests {
    private let endpoint = ServerEndpoint(serverID: "srv_1", baseURL: "https://team.example.com")

    @MainActor
    @Test("Loads shell bootstrap, caches data, updates brand & pending count, and resolves L1 Tone IR slots")
    func bootstrapLoadAndManifestSlots() async {
        let api = MockHubAPIClient()
        let cache = MockHubOfflineCache()
        var reportedBrand: BrandConfig?
        var reportedPendingCount: Int?

        let l1Doc = ToneIRDocument(
            title: "今日概览",
            blocks: [
                ToneIRBlock(
                    id: "m1",
                    type: "MetricStrip",
                    items: [["label": .string("今日工单"), "value": .string("12")]]
                ),
            ]
        )
        let manifest = UIManifest(
            extensions: [
                UIManifestExtension(
                    slug: FDBExtensionSlugs.workspaceHubChat,
                    enabled: true,
                    status: "ready",
                    capabilities: [FDBExtensionSlugs.workspaceHubChatCapability]
                ),
            ],
            slots: [
                UIManifestSlot(
                    id: "hub_widget",
                    slot: "nav.workspace",
                    extensionID: "ext.ops",
                    title: "运营概览",
                    renderTier: "l1_block",
                    meta: UIManifestSlotMeta(platforms: ["mobile"], toneIR: l1Doc)
                ),
            ]
        )

        let bootstrap = ShellBootstrap(
            brand: BrandConfig(brandName: "StarCore", brandNameZh: "星核工作区"),
            me: ShellAuthMe(user: UserProfile(id: "u1", username: "alice", displayName: "林晓")),
            spaces: [SpaceSummary(id: "s1", slug: "ops", name: "运营空间")],
            pendingApprovalsCount: 3,
            uiManifest: manifest
        )
        await api.setBootstrapResult(.success(CachedResponse(value: bootstrap, etag: "\"v1\"", notModified: false)))
        await api.setConversationsResult(.success([ConversationSummary(id: "c1", title: "周报整理", unreadCount: 2)]))

        let vm = HubViewModel(
            endpoint: endpoint,
            apiClient: api,
            offlineCacheStore: cache,
            onBrandUpdated: { reportedBrand = $0 },
            onPendingApprovalsCountChanged: { reportedPendingCount = $0 }
        )

        await vm.load()

        #expect(vm.workspaceName == "星核工作区")
        #expect(vm.userDisplayName == "林晓")
        #expect(vm.pendingApprovalsCount == 3)
        #expect(vm.isChatAvailable == true)
        #expect(vm.conversations.count == 1)
        #expect(vm.nativeWidgets.count == 1)
        #expect(vm.isOffline == false)
        #expect(reportedBrand?.brandNameZh == "星核工作区")
        #expect(reportedPendingCount == 3)
    }

    @MainActor
    @Test("Falls back cleanly to offline cache when network is unavailable")
    func offlineCacheFallback() async {
        let api = MockHubAPIClient()
        let cache = MockHubOfflineCache()
        await cache.seed(
            conversations: [ConversationSummary(id: "c_cached", title: "离线历史会话")],
            spaces: [SpaceSummary(id: "s1", slug: "docs", name: "资料库")],
            approvals: [
                ApprovalItem(id: "a1", title: "折扣审批", status: .pending),
                ApprovalItem(id: "a2", title: "已完结", status: .approved),
            ],
            brand: BrandConfig(brandName: "Cached Org", brandNameZh: "缓存工作区")
        )
        await api.setBootstrapResult(.failure(FDBAppError.networkUnavailable()))

        let vm = HubViewModel(
            endpoint: endpoint,
            apiClient: api,
            offlineCacheStore: cache
        )

        await vm.load()

        #expect(vm.isOffline == true)
        #expect(vm.error == nil)
        #expect(vm.workspaceName == "缓存工作区")
        #expect(vm.pendingApprovalsCount == 1)
        #expect(vm.conversations.first?.id == "c_cached")
    }

    @MainActor
    @Test("Creates new conversation, prepends to list, and triggers navigation callback")
    func createConversationNavigation() async {
        let api = MockHubAPIClient()
        let cache = MockHubOfflineCache()
        var navigatedID: String?

        await api.setCreateConversationResult(.success(ConversationSummary(id: "conv_42", title: "项目规划")))

        let vm = HubViewModel(
            endpoint: endpoint,
            apiClient: api,
            offlineCacheStore: cache,
            onOpenConversation: { navigatedID = $0 }
        )
        vm.isChatAvailable = true

        await vm.createNewConversation(title: "项目规划")

        #expect(navigatedID == "conv_42")
        #expect(vm.conversations.first?.id == "conv_42")
        #expect(vm.isCreatingConversation == false)
    }

    @MainActor
    @Test("Gracefully hides chat and skips conversation API calls when workspace-hub-chat is not installed on fde server")
    func degradesChatGracefullyWhenHubChatNotInstalled() async {
        let api = MockHubAPIClient()
        let cache = MockHubOfflineCache()

        let fdeManifest = UIManifest(
            profile: "fde",
            capabilities: ["fts": true, "native_tools": true],
            extensions: [
                UIManifestExtension(slug: "ext-vfs", enabled: true, status: "active"),
                UIManifestExtension(slug: "ext-tables", enabled: true, status: "active"),
            ],
            slots: []
        )
        let bootstrap = ShellBootstrap(
            brand: BrandConfig(brandName: "FDE Core", brandNameZh: "星核核心"),
            me: ShellAuthMe(user: UserProfile(id: "u1", username: "alice", displayName: "林晓")),
            spaces: [SpaceSummary(id: "s1", slug: "ops", name: "运营空间")],
            pendingApprovalsCount: 2,
            capabilities: ["fts": true],
            profile: "fde",
            uiManifest: fdeManifest
        )
        await api.setBootstrapResult(.success(CachedResponse(value: bootstrap, etag: "\"v2\"", notModified: false)))

        let vm = HubViewModel(
            endpoint: endpoint,
            apiClient: api,
            offlineCacheStore: cache
        )

        await vm.load()

        #expect(vm.isChatAvailable == false)
        #expect(vm.conversations.isEmpty)
        #expect(vm.pendingApprovalsCount == 2)
        #expect(vm.spaces.count == 1)
        #expect(vm.error == nil)
        #expect(await api.listConversationsCallCount == 0)

        // Attempting to create a conversation degrades cleanly without hitting network
        await vm.createNewConversation(title: "尝试新建")
        #expect(await api.createConversationCallCount == 0)
        #expect(vm.error?.recoveryAction == .contactAdmin)
    }

    @MainActor
    @Test("Gracefully degrades chat if workspace-hub-chat becomes unavailable at runtime")
    func degradesChatOnRuntimePluginUnavailable() async {
        let api = MockHubAPIClient()
        let cache = MockHubOfflineCache()

        let manifest = UIManifest(
            extensions: [UIManifestExtension(slug: FDBExtensionSlugs.workspaceHubChat, enabled: true, status: "ready")]
        )
        let bootstrap = ShellBootstrap(
            brand: BrandConfig(brandName: "Workspace"),
            me: ShellAuthMe(user: UserProfile(id: "u1", username: "alice")),
            uiManifest: manifest
        )
        await api.setBootstrapResult(.success(CachedResponse(value: bootstrap, etag: nil, notModified: false)))
        await api.setConversationsResult(.failure(FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceHubChat)))

        let vm = HubViewModel(endpoint: endpoint, apiClient: api, offlineCacheStore: cache)
        await vm.load()

        #expect(vm.isChatAvailable == false)
        #expect(vm.conversations.isEmpty)
        #expect(vm.error == nil)
    }
}
