import FDBCore
import FeatureSpaces
import Foundation
import Testing

private actor MockSpacesAPIClient: FDBAPIClientProtocol {
    var spacesResult: Result<[SpaceSummary], any Error> = .success([])
    var treeByPath: [String: [FileTreeNode]] = [:]
    var fileByPath: [String: FileContent] = [:]
    var searchHits: [SearchHit] = []
    var manifest = UIManifest()

    func configure(
        spaces: [SpaceSummary],
        treeByPath: [String: [FileTreeNode]] = [:],
        fileByPath: [String: FileContent] = [:],
        searchHits: [SearchHit] = [],
        manifest: UIManifest = UIManifest()
    ) {
        self.spacesResult = .success(spaces)
        self.treeByPath = treeByPath
        self.fileByPath = fileByPath
        self.searchHits = searchHits
        self.manifest = manifest
    }

    func fetchHealth(baseURL: String) async throws -> ServerHealthResponse { ServerHealthResponse() }
    func fetchCapabilities(baseURL: String, ifNoneMatch: String?) async throws -> CachedResponse<ServerCapabilities> {
        CachedResponse(value: ServerCapabilities(), etag: nil, notModified: false)
    }
    func fetchShellBootstrap(endpoint: ServerEndpoint, ifNoneMatch: String?) async throws -> CachedResponse<ShellBootstrap> {
        CachedResponse(value: ShellBootstrap(), etag: nil, notModified: false)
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

    func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary] {
        try spacesResult.get()
    }
    func fetchSpaceTree(endpoint: ServerEndpoint, spaceSlug: String, path: String?) async throws -> [FileTreeNode] {
        treeByPath[path ?? ""] ?? []
    }
    func fetchSpaceFile(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> FileContent {
        fileByPath[path] ?? FileContent(path: path, name: path, content: "")
    }
    func search(endpoint: ServerEndpoint, query: String, spaceSlug: String?, limit: Int?) async throws -> [SearchHit] {
        searchHits
    }
    func listConversations(endpoint: ServerEndpoint, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ConversationSummary] { [] }
    func createConversation(endpoint: ServerEndpoint, request: CreateConversationRequest) async throws -> ConversationSummary {
        ConversationSummary(id: "c1", title: "对话")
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
    func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest { manifest }
}

private actor MockSpacesCache: OfflineCacheStoreProtocol {
    var spaces: [SpaceSummary] = []

    func clearServerCache(serverID: String) async throws {}
    func upsertServerProfile(_ profile: ServerProfile) async throws {}
    func listServerProfiles() async throws -> [ServerProfile] { [] }
    func getActiveServerProfile() async throws -> ServerProfile? { nil }
    func setActiveServer(serverID: String) async throws {}
    func removeServerProfile(serverID: String) async throws {}
    func cacheSpaces(_ spaces: [SpaceSummary], for serverID: String) async throws { self.spaces = spaces }
    func readSpaces(for serverID: String) async throws -> [SpaceSummary] { spaces }
    func cacheConversations(_ conversations: [ConversationSummary], for serverID: String) async throws {}
    func readConversations(for serverID: String) async throws -> [ConversationSummary] { [] }
    func cacheMessages(_ messages: [ChatMessage], conversationID: String, for serverID: String) async throws {}
    func readMessages(conversationID: String, for serverID: String) async throws -> [ChatMessage] { [] }
    func cacheApprovals(_ approvals: [ApprovalItem], for serverID: String) async throws {}
    func readApprovals(for serverID: String) async throws -> [ApprovalItem] { [] }
    func cacheBrand(_ brand: BrandConfig, etag: String?, for serverID: String) async throws {}
    func readBrand(for serverID: String) async throws -> BrandConfig? { nil }
    func enqueueOutboxMutation(_ mutation: OutboxMutation) async throws {}
    func listPendingOutboxMutations(for serverID: String) async throws -> [OutboxMutation] { [] }
    func recordOutboxFailure(idempotencyKey: String, lastError: String?) async throws {}
    func removeOutboxMutation(idempotencyKey: String) async throws {}
}

@Suite("FeatureSpaces ViewModel")
struct FeatureSpacesTests {
    private let endpoint = ServerEndpoint(serverID: "srv_1", baseURL: "https://team.example.com")

    @MainActor
    @Test("Loads spaces, resolves ui-manifest mobile fallback cards, drills down tree, and previews file")
    func spacesTreeAndFilePreview() async {
        let api = MockSpacesAPIClient()
        let cache = MockSpacesCache()

        let space = SpaceSummary(id: "sp1", slug: "eng", name: "工程知识库", fileCount: 12)
        let dirNode = FileTreeNode(path: "docs", name: "docs", kind: .directory)
        let fileNode = FileTreeNode(path: "docs/spec.md", name: "spec.md", kind: .file, sizeBytes: 2048)
        let fileContent = FileContent(path: "docs/spec.md", name: "spec.md", content: "# 架构文档", mimeType: "text/markdown", sizeBytes: 2048)
        let manifest = UIManifest(
            slots: [
                UIManifestSlot(
                    id: "office_tab",
                    slot: "space.previewTab",
                    extensionID: "ext.office",
                    title: "Online Sheet",
                    titleZh: "在线表格编辑",
                    renderTier: "l2_iframe",
                    entryURL: "/api/v1/ext/office/editor",
                    meta: UIManifestSlotMeta(
                        platforms: ["desktop"],
                        mobileFallback: MobileFallbackPolicy(mode: .summaryCard, hintZh: "请在电脑端编辑复杂表格")
                    )
                ),
            ]
        )

        await api.configure(
            spaces: [space],
            treeByPath: [
                "": [dirNode],
                "docs": [fileNode],
            ],
            fileByPath: ["docs/spec.md": fileContent],
            manifest: manifest
        )

        let vm = SpacesViewModel(endpoint: endpoint, apiClient: api, offlineCacheStore: cache)
        await vm.loadSpaces()

        #expect(vm.spaces.count == 1)
        #expect(vm.fallbackCards.count == 1)
        #expect(vm.fallbackCards[0].safeEntryURL == "/api/v1/ext/office/editor")

        await vm.openSpace(space)
        #expect(vm.pane == .tree)
        #expect(vm.treeNodes == [dirNode])

        await vm.openTreeNode(dirNode)
        #expect(vm.currentPath == "docs")
        #expect(vm.treeNodes == [fileNode])

        await vm.openTreeNode(fileNode)
        #expect(vm.pane == .filePreview)
        #expect(vm.previewFile?.content == "# 架构文档")
        #expect(vm.previewFile?.sizeBytes == 2048)

        let steppedBackToTree = await vm.navigateUp()
        #expect(steppedBackToTree == true)
        #expect(vm.pane == .tree)
    }

    @MainActor
    @Test("Executes search and opens hit using resolved rel_path / route_hint")
    func searchAndOpenHit() async throws {
        let api = MockSpacesAPIClient()
        let cache = MockSpacesCache()

        // Verify SearchHit decoding from live route_hint / meta.rel_path
        let hitJSON = Data(#"{"id":"h1","space_slug":"eng","title":"发布清单","snippet":"上线前检查","route_hint":"/spaces/eng?file=docs%2Frelease.md"}"#.utf8)
        let decodedHit = try JSONDecoder().decode(SearchHit.self, from: hitJSON)
        let preview = FileContent(path: "docs/release.md", name: "release.md", content: "1. 跑全量单测", sizeBytes: 512)

        await api.configure(
            spaces: [SpaceSummary(id: "sp1", slug: "eng", name: "工程知识库")],
            fileByPath: ["docs/release.md": preview],
            searchHits: [decodedHit]
        )

        let vm = SpacesViewModel(endpoint: endpoint, apiClient: api, offlineCacheStore: cache)
        vm.searchQuery = "发布清单"
        await vm.submitSearch()

        #expect(vm.pane == .search)
        #expect(vm.searchHits.count == 1)

        await vm.openSearchHit(vm.searchHits[0])
        #expect(vm.pane == .filePreview)
        #expect(vm.previewFile?.path == "docs/release.md")
        #expect(vm.previewFile?.content == "1. 跑全量单测")
    }

    @MainActor
    @Test("Resolves human-readable spaceDisplayName and routes non-file search hits via resourceURI / routeHint deep links")
    func humanSpaceDisplayNameAndNonFileSearchHitRouting() async {
        let api = MockSpacesAPIClient()
        let cache = MockSpacesCache()
        var openedDeepLinks: [String] = []

        let approvalHit = SearchHit(
            id: "h_appr",
            spaceSlug: "eng",
            path: nil,
            title: "数据库变更审批",
            snippet: "待审批申请",
            resourceURI: "fdb://approvals/appr_77"
        )
        let chatRouteHit = SearchHit(
            id: "h_chat",
            spaceSlug: "eng",
            path: nil,
            title: "架构讨论记录",
            snippet: "上周会议纪要",
            routeHint: "/conversations/conv_88"
        )

        await api.configure(
            spaces: [SpaceSummary(id: "sp1", slug: "eng", name: "工程知识库")],
            searchHits: [approvalHit, chatRouteHit]
        )

        let vm = SpacesViewModel(
            endpoint: endpoint,
            apiClient: api,
            offlineCacheStore: cache,
            onOpenDeepLink: { openedDeepLinks.append($0) }
        )
        await vm.loadSpaces()
        #expect(vm.spaceDisplayName(for: "eng") == "工程知识库")

        await vm.openSearchHit(approvalHit)
        await vm.openSearchHit(chatRouteHit)
        #expect(openedDeepLinks == ["fdb://approvals/appr_77", "fdb://chat/conv_88"])
    }
}
