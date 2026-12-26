import FDBCore
import FDBDiagnostics
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FDBSystemIntegrations
import FDBVoiceCapture
import Foundation

/// Launch argument detectors controlling hermetic XCUITest fixture bootstrapping.
public enum FDBLaunchArguments: Sendable {
    public static let hermeticUITestFlag = "--uitest-hermetic"

    public static func isHermeticUITestLaunch(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        arguments.contains(hermeticUITestFlag)
    }
}

/// Deterministic, zero-network, zero-Keychain-disk fixture workspace (`"星核演示空间"`)
/// powering `--uitest-hermetic` end-to-end UI tests and fast integration tests.
public enum HermeticUITestFixture: Sendable {
    public static let serverID = "srv_hermetic_demo"
    public static let workspaceName = "星核演示空间"
    public static let baseURL = "https://demo.fdbase.example"
    public static let conversationID = "conv_demo_arch"
    public static let approvalID = "apv_demo_prod_deploy"
    public static let spaceSlug = "engineering"
    public static let readmePath = "README.md"

    public static var demoServer: ServerProfile {
        ServerProfile(
            id: serverID,
            name: workspaceName,
            baseURL: baseURL,
            isActive: true
        )
    }

    public static var demoUser: UserProfile {
        UserProfile(
            id: "usr_demo_architect",
            username: "lin.arch",
            displayName: "林架构师",
            email: "architect@fdbase.example",
            roles: ["owner"]
        )
    }

    public static var demoOrg: OrgSummary {
        OrgSummary(
            id: "org_xinghe",
            name: workspaceName,
            slug: "xinghe-demo",
            mode: "enterprise"
        )
    }

    public static var demoSpace: SpaceSummary {
        SpaceSummary(
            id: "sp_eng_01",
            slug: spaceSlug,
            name: "工程研发空间",
            description: "核心客户端架构规范与发布检查清单",
            role: "editor",
            fileCount: 1,
            updatedAt: "2026-12-26T08:00:00Z"
        )
    }

    public static var demoReadmeContent: String {
        """
        # 星核演示空间研发手册

        欢迎进入离线可验证的纯原生移动工作区。

        ```swift
        struct WorkspaceStatus: Sendable {
            let name: String = "星核演示空间"
            let ready: Bool = true
        }
        ```

        - 所有高风险变更均通过人工审批闭环确认。
        - 支持离线全文检索与防打断会议随手录音。
        """
    }

    public static var demoConversation: ConversationSummary {
        ConversationSummary(
            id: conversationID,
            title: "移动端架构巡检与发布核对",
            spaceSlug: spaceSlug,
            lastMessagePreview: "已完成全模块静态门禁与离线检索校验。",
            unreadCount: 0,
            updatedAt: "2026-12-26T08:30:00Z",
            isPinned: true,
            lastSeq: 2
        )
    }

    public static var demoMessages: [ChatMessage] {
        [
            ChatMessage(
                id: "msg_demo_1",
                conversationID: conversationID,
                role: .user,
                content: "请汇总当前移动端工作区发布前核对结果，并附上示例代码。",
                createdAt: "2026-12-26T08:29:00Z",
                seq: 1
            ),
            ChatMessage(
                id: "msg_demo_2",
                conversationID: conversationID,
                role: .assistant,
                content: """
                已完成「星核演示空间」发布前核对，各项指标正常：

                ```swift
                let status = ReleaseChecklist(allGatesGreen: true, pendingApprovals: 1)
                ```

                您可以在「审批」页确认待处理的网关变更申请。
                """,
                toolCalls: [
                    ChatToolCall(
                        id: "tc_demo_1",
                        toolName: "workspace.inspect_release_gates",
                        humanSummary: "已核对工程研发空间 README.md",
                        status: .completed
                    ),
                ],
                createdAt: "2026-12-26T08:30:00Z",
                seq: 2
            ),
        ]
    }

    public static var demoApproval: ApprovalItem {
        ApprovalItem(
            id: approvalID,
            title: "生产环境网关路由配置变更审批",
            contextSummary: "将移动端静态资源缓存策略升级为按版本指纹校验。",
            riskLevel: .l2,
            status: .pending,
            requestedByName: "发布助手",
            spaceSlug: spaceSlug,
            scope: ["gateway.routes.write"],
            parameters: [
                "target_env": "production",
                "change_ticket": "REL-2026-12",
            ],
            createdAt: "2026-12-26T08:15:00Z",
            expiresAt: "2026-12-27T08:15:00Z"
        )
    }

    public static var demoBootstrap: ShellBootstrap {
        ShellBootstrap(
            setup: ShellSetupStatus(initialized: true, setupTokenRequired: false, mode: "enterprise"),
            brand: BrandConfig(brandName: workspaceName, brandNameZh: workspaceName, tagline: "沉静高信任移动工作区"),
            me: ShellAuthMe(
                user: demoUser,
                org: demoOrg,
                authMethod: .bearer,
                sessionID: "sess_hermetic_01",
                hasPassword: true,
                mustChangePassword: false
            ),
            spaces: [demoSpace],
            pendingApprovalsCount: 1,
            capabilities: [
                FDBExtensionSlugs.workspaceHubChat: true,
                FDBExtensionSlugs.workspaceMeetings: true,
            ],
            profile: "enterprise",
            uiManifest: UIManifest(
                version: 1,
                profile: "enterprise",
                capabilities: [
                    FDBExtensionSlugs.workspaceHubChat: true,
                    FDBExtensionSlugs.workspaceMeetings: true,
                ],
                extensions: [
                    UIManifestExtension(slug: FDBExtensionSlugs.workspaceHubChat, enabled: true, status: "ready"),
                    UIManifestExtension(slug: FDBExtensionSlugs.workspaceMeetings, enabled: true, status: "ready"),
                ]
            )
        )
    }
}

/// Zero-network, deterministic in-memory ``FDBAPIClientProtocol`` implementation for `--uitest-hermetic`.
public actor HermeticUITestAPIClient: FDBAPIClientProtocol {
    private var spaces: [SpaceSummary] = [HermeticUITestFixture.demoSpace]
    private var conversations: [ConversationSummary] = [HermeticUITestFixture.demoConversation]
    private var messagesByConversation: [String: [ChatMessage]] = [
        HermeticUITestFixture.conversationID: HermeticUITestFixture.demoMessages,
    ]
    private var approvals: [ApprovalItem] = [HermeticUITestFixture.demoApproval]
    private var sessions: [SessionInfo] = [
        SessionInfo(
            id: "sess_hermetic_01",
            ipAddr: "10.0.0.12",
            userAgent: FDBVersion.userAgent(),
            createdAt: "2026-12-26T08:00:00Z",
            lastSeenAt: "2026-12-26T08:30:00Z",
            current: true
        ),
    ]

    public init() {}

    public func fetchHealth(baseURL: String) async throws -> ServerHealthResponse {
        _ = baseURL
        return ServerHealthResponse(status: "ok", service: "fdbased", version: "1.4.0")
    }

    public func fetchCapabilities(baseURL: String, ifNoneMatch: String?) async throws -> CachedResponse<ServerCapabilities> {
        _ = (baseURL, ifNoneMatch)
        return CachedResponse(
            value: ServerCapabilities(
                serverVersion: "1.4.0",
                apiVersion: "v1",
                oidcEnabled: false
            ),
            etag: "W/\"hermetic-caps-1\"",
            notModified: false
        )
    }

    public func fetchShellBootstrap(endpoint: ServerEndpoint, ifNoneMatch: String?) async throws -> CachedResponse<ShellBootstrap> {
        _ = (endpoint, ifNoneMatch)
        let pendingCount = approvals.filter { $0.status == .pending }.count
        var boot = HermeticUITestFixture.demoBootstrap
        boot = ShellBootstrap(
            setup: boot.setup,
            brand: boot.brand,
            me: boot.me,
            spaces: spaces,
            pendingApprovalsCount: pendingCount,
            capabilities: boot.capabilities,
            profile: boot.profile,
            uiManifest: boot.uiManifest
        )
        return CachedResponse(
            value: boot,
            etag: "W/\"hermetic-boot-\(pendingCount)\"",
            notModified: false
        )
    }

    public func fetchBrand(endpoint: ServerEndpoint) async throws -> BrandConfig {
        _ = endpoint
        return HermeticUITestFixture.demoBootstrap.brand
    }

    public func login(endpoint: ServerEndpoint, request: LoginRequest) async throws -> LoginResponse {
        _ = (endpoint, request)
        return LoginResponse(
            sessionID: "sess_hermetic_01",
            desktopToken: "fdb_hermetic_demo_token",
            user: HermeticUITestFixture.demoUser,
            org: HermeticUITestFixture.demoOrg
        )
    }

    public func fetchAuthMe(endpoint: ServerEndpoint) async throws -> ShellAuthMe {
        _ = endpoint
        return ShellAuthMe(
            user: HermeticUITestFixture.demoUser,
            org: HermeticUITestFixture.demoOrg,
            authMethod: .bearer,
            sessionID: "sess_hermetic_01",
            hasPassword: true
        )
    }

    public func listAuthSessions(endpoint: ServerEndpoint) async throws -> [SessionInfo] {
        _ = endpoint
        return sessions
    }

    public func revokeAuthSession(endpoint: ServerEndpoint, sessionID: String) async throws -> Bool {
        _ = endpoint
        sessions.removeAll { $0.id == sessionID }
        return true
    }

    public func logout(endpoint: ServerEndpoint) async throws -> Bool {
        _ = endpoint
        return true
    }

    public func previewPairCode(baseURL: String, code: String) async throws -> PairCodePreview {
        _ = code
        return PairCodePreview(
            orgName: HermeticUITestFixture.workspaceName,
            origin: baseURL,
            username: HermeticUITestFixture.demoUser.username,
            displayName: HermeticUITestFixture.demoUser.displayName,
            expiresAt: "2026-12-27T08:00:00Z"
        )
    }

    public func redeemPairCode(baseURL: String, request: PairCodeRedeemRequest) async throws -> PairCodeRedeemResponse {
        _ = (baseURL, request)
        return PairCodeRedeemResponse(
            result: PairCodeRedeemResult(
                desktopToken: "fdb_hermetic_paired_token",
                sessionID: "sess_hermetic_pair",
                user: HermeticUITestFixture.demoUser,
                org: HermeticUITestFixture.demoOrg
            )
        )
    }

    public func listOIDCProviders(baseURL: String) async throws -> [OIDCProvider] {
        _ = baseURL
        return []
    }

    public func exchangeDesktopOIDCCode(baseURL: String, request: DesktopExchangeRequest) async throws -> LoginResponse {
        _ = (baseURL, request)
        return LoginResponse(
            sessionID: "sess_hermetic_oidc",
            desktopToken: "fdb_hermetic_oidc_token",
            user: HermeticUITestFixture.demoUser,
            org: HermeticUITestFixture.demoOrg
        )
    }

    public func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary] {
        _ = endpoint
        return spaces
    }

    public func fetchSpaceTree(endpoint: ServerEndpoint, spaceSlug: String, path: String?) async throws -> [FileTreeNode] {
        _ = (endpoint, spaceSlug, path)
        return [
            FileTreeNode(
                path: HermeticUITestFixture.readmePath,
                name: HermeticUITestFixture.readmePath,
                kind: .file,
                sizeBytes: Int64(HermeticUITestFixture.demoReadmeContent.utf8.count),
                mimeType: "text/markdown",
                updatedAt: "2026-12-26T08:00:00Z"
            ),
        ]
    }

    public func fetchSpaceFile(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> FileContent {
        _ = (endpoint, spaceSlug)
        return FileContent(
            path: path,
            name: (path as NSString).lastPathComponent,
            content: HermeticUITestFixture.demoReadmeContent,
            mimeType: "text/markdown",
            sizeBytes: Int64(HermeticUITestFixture.demoReadmeContent.utf8.count),
            updatedAt: "2026-12-26T08:00:00Z"
        )
    }

    public func search(endpoint: ServerEndpoint, query: String, spaceSlug: String?, limit: Int?) async throws -> [SearchHit] {
        _ = (endpoint, spaceSlug, limit)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        if HermeticUITestFixture.demoReadmeContent.localizedCaseInsensitiveContains(q)
            || HermeticUITestFixture.readmePath.localizedCaseInsensitiveContains(q)
            || "研发手册".localizedCaseInsensitiveContains(q) {
            return [
                SearchHit(
                    id: "hit_readme",
                    spaceSlug: HermeticUITestFixture.spaceSlug,
                    path: HermeticUITestFixture.readmePath,
                    title: HermeticUITestFixture.readmePath,
                    snippet: "星核演示空间研发手册 — 核心客户端架构规范与发布检查清单"
                ),
            ]
        }
        return []
    }

    public func listConversations(endpoint: ServerEndpoint, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ConversationSummary] {
        _ = (endpoint, spaceSlug, limit, offset)
        return conversations
    }

    public func createConversation(endpoint: ServerEndpoint, request: CreateConversationRequest) async throws -> ConversationSummary {
        _ = endpoint
        let nextIndex = conversations.count + 1
        let created = ConversationSummary(
            id: "conv_demo_new_\(nextIndex)",
            title: request.title ?? "新建工作区对话 \(nextIndex)",
            spaceSlug: request.spaceSlug ?? HermeticUITestFixture.spaceSlug,
            lastMessagePreview: nil,
            unreadCount: 0,
            updatedAt: "2026-12-26T09:00:00Z"
        )
        conversations.insert(created, at: 0)
        messagesByConversation[created.id] = []
        return created
    }

    public func fetchUnreadSummary(endpoint: ServerEndpoint, spaceSlug: String?) async throws -> ConversationUnreadSummary {
        _ = (endpoint, spaceSlug)
        return ConversationUnreadSummary(totalUnread: 0, totalUnreadMentions: 0, items: [])
    }

    public func listMessages(endpoint: ServerEndpoint, conversationID: String, afterSeq: Int64?, limit: Int?) async throws -> [ChatMessage] {
        _ = (endpoint, limit)
        let all = messagesByConversation[conversationID] ?? []
        if let afterSeq {
            return all.filter { ($0.seq ?? 0) > afterSeq }
        }
        return all
    }

    public func sendMessage(endpoint: ServerEndpoint, conversationID: String, request: SendMessageRequest) async throws -> SendMessageResult {
        _ = endpoint
        var list = messagesByConversation[conversationID] ?? []
        let nextSeq = Int64(list.count + 1)
        let userMsg = ChatMessage(
            id: "msg_user_\(nextSeq)",
            conversationID: conversationID,
            role: .user,
            content: request.content,
            createdAt: "2026-12-26T09:01:00Z",
            seq: nextSeq
        )
        let replyMsg = ChatMessage(
            id: "msg_assistant_\(nextSeq + 1)",
            conversationID: conversationID,
            role: .assistant,
            content: "已收到您的指令：「\(request.content)」，当前演示环境状态正常。",
            createdAt: "2026-12-26T09:01:01Z",
            seq: nextSeq + 1
        )
        list.append(userMsg)
        list.append(replyMsg)
        messagesByConversation[conversationID] = list
        return SendMessageResult(userMessage: userMsg, lastSeq: nextSeq + 1)
    }

    public func stopConversation(endpoint: ServerEndpoint, conversationID: String) async throws -> Bool {
        _ = (endpoint, conversationID)
        return true
    }

    public func markConversationRead(endpoint: ServerEndpoint, conversationID: String, lastReadSeq: Int64) async throws -> Bool {
        _ = (endpoint, conversationID, lastReadSeq)
        return true
    }

    public func listApprovals(endpoint: ServerEndpoint, status: String?, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ApprovalItem] {
        _ = (endpoint, spaceSlug, limit, offset)
        if let status, status.lowercased() == "pending" {
            return approvals.filter { $0.status == .pending }
        }
        return approvals
    }

    public func fetchApprovalCount(endpoint: ServerEndpoint, status: String?, spaceSlug: String?) async throws -> ApprovalCountSummary {
        _ = (endpoint, status, spaceSlug)
        let pending = approvals.filter { $0.status == .pending }.count
        let approved = approvals.filter { $0.status == .approved }.count
        let rejected = approvals.filter { $0.status == .rejected }.count
        return ApprovalCountSummary(
            count: pending,
            pending: pending,
            approved: approved,
            rejected: rejected,
            total: approvals.count
        )
    }

    public func fetchApproval(endpoint: ServerEndpoint, approvalID: String) async throws -> ApprovalItem {
        _ = endpoint
        if let match = approvals.first(where: { $0.id == approvalID }) {
            return match
        }
        return HermeticUITestFixture.demoApproval
    }

    public func fetchApprovalTimeline(endpoint: ServerEndpoint, approvalID: String) async throws -> [ApprovalTimelineEntry] {
        _ = endpoint
        return [
            ApprovalTimelineEntry(
                id: "tl_demo_1",
                approvalID: approvalID,
                actorName: "发布助手",
                action: "created",
                humanAction: "发起变更申请",
                createdAt: "2026-12-26T08:15:00Z"
            ),
        ]
    }

    public func decideApproval(
        endpoint: ServerEndpoint,
        approvalID: String,
        decision: ApprovalDecision,
        idempotencyKey: String
    ) async throws -> DecideApprovalResponse {
        _ = (endpoint, idempotencyKey)
        let newStatus: ApprovalStatus = decision.decision == .approve ? .approved : .rejected
        if let idx = approvals.firstIndex(where: { $0.id == approvalID }) {
            let old = approvals[idx]
            let updated = ApprovalItem(
                id: old.id,
                title: old.title,
                contextSummary: old.contextSummary,
                riskLevel: old.riskLevel,
                status: newStatus,
                requestedByName: old.requestedByName,
                spaceSlug: old.spaceSlug,
                actionURI: old.actionURI,
                scope: old.scope,
                parameters: old.parameters,
                payload: old.payload,
                createdAt: old.createdAt,
                expiresAt: old.expiresAt
            )
            approvals[idx] = updated
            return DecideApprovalResponse(id: updated.id, status: newStatus, approval: updated)
        }
        return DecideApprovalResponse(id: approvalID, status: newStatus, approval: nil)
    }

    public func fetchDashboardOverview(endpoint: ServerEndpoint, days: Int?, spaceSlug: String?) async throws -> DashboardOverview {
        _ = (endpoint, days, spaceSlug)
        let pending = approvals.filter { $0.status == .pending }
        return DashboardOverview(
            pendingApprovalsCount: pending.count,
            unreadConversationsCount: 0,
            activeSpacesCount: spaces.count,
            recentSpaces: spaces,
            recentApprovals: pending
        )
    }

    public func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest {
        _ = endpoint
        return HermeticUITestFixture.demoBootstrap.uiManifest
    }
}

/// Zero-network ``FDBSSEClientProtocol`` keeping stream subscriptions calm during `--uitest-hermetic`.
public struct HermeticUITestSSEClient: FDBSSEClientProtocol, Sendable {
    public init() {}

    public func streamConversationEvents(
        endpoint: ServerEndpoint,
        conversationID: String,
        afterSeq: Int64?,
        runID: String?
    ) -> AsyncThrowingStream<SSEFrame, any Error> {
        _ = (endpoint, conversationID, afterSeq, runID)
        return AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    public func streamAuthEvents(
        endpoint: ServerEndpoint,
        lastEventID: String?
    ) -> AsyncThrowingStream<SSEFrame, any Error> {
        _ = (endpoint, lastEventID)
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { _ in }
        }
    }
}

/// Hardware-independent audio session configurator for `--uitest-hermetic` voice capture flows.
actor HermeticVoiceSessionConfigurator: AudioSessionConfiguring {
    func configureAndActivate(_ configuration: AudioSessionConfiguration) async throws -> AudioRouteDescriptor {
        _ = configuration
        return .builtInDefault
    }

    func rebindPreferredInputRoute() async throws -> AudioRouteDescriptor {
        .builtInDefault
    }

    func currentInputRoute() async -> AudioRouteDescriptor {
        .builtInDefault
    }

    func deactivate() async throws {}
}

/// Hardware-independent audio input adapter for `--uitest-hermetic` voice capture flows.
actor HermeticVoiceAudioInput: VoiceProcessingAudioInputProtocol {
    private var capturing = false

    func startCapture(
        sampleRate: Double,
        enableVoiceProcessing: Bool,
        mode: AudioSessionModeChoice
    ) async throws -> VoiceProcessingCapabilities {
        _ = (sampleRate, enableVoiceProcessing)
        capturing = true
        return VoiceProcessingCapabilities(
            hardwareAECEnabled: true,
            hardwareAGCEnabled: true,
            hardwareNSEnabled: true,
            mode: mode
        )
    }

    func pauseCapture() async {
        capturing = false
    }

    func resumeCapture() async throws {
        capturing = true
    }

    func rebindInputRoute(_ route: AudioRouteDescriptor) async throws {
        _ = route
    }

    func stopCapture() async {
        capturing = false
    }
}

/// Zero-network ``CaptureSessionSyncClientProtocol`` for `--uitest-hermetic` voice capture flows.
actor HermeticCaptureSyncClient: CaptureSessionSyncClientProtocol {
    func createCaptureSession(
        endpoint: ServerEndpoint,
        request: CreateCaptureSessionRequest
    ) async throws -> CaptureSessionDTO {
        _ = endpoint
        return CaptureSessionDTO(
            id: "cs_hermetic_01",
            spaceID: request.spaceID ?? "sp_personal",
            spaceSlug: request.spaceSlug ?? "personal-demo",
            deviceID: request.deviceID,
            sourceType: request.sourceType.rawValue,
            channelLayout: request.channelLayout.rawValue,
            startedAt: request.startedAt,
            status: "recording",
            isPrimary: true,
            qualityScore: request.qualityScore
        )
    }

    func uploadSegmentAudioToVFS(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        sessionID: String,
        fileName: String,
        sha256: String,
        wavData: Data
    ) async throws -> String {
        _ = (endpoint, spaceSlug, sessionID, sha256, wavData)
        return "vfs_hermetic_\(fileName)"
    }

    func uploadSegment(
        endpoint: ServerEndpoint,
        sessionID: String,
        request: UploadCaptureSegmentRequest
    ) async throws -> CaptureAudioSegmentDTO {
        _ = endpoint
        return CaptureAudioSegmentDTO(
            id: "seg_hermetic_\(request.seqNo)",
            sessionID: sessionID,
            seqNo: request.seqNo,
            startMs: request.startMs,
            endMs: request.endMs,
            sha256: request.sha256,
            audioFingerprint: request.audioFingerprint,
            durationMs: request.durationMs,
            sizeBytes: request.sizeBytes,
            dedupStatus: "unique",
            isDuplicate: false
        )
    }

    func finalizeCaptureSession(
        endpoint: ServerEndpoint,
        sessionID: String,
        request: FinalizeCaptureSessionRequest
    ) async throws -> CaptureSessionDTO {
        _ = endpoint
        return CaptureSessionDTO(
            id: sessionID,
            status: "finalized",
            meetingID: "mtg_hermetic_01",
            isPrimary: true,
            qualityScore: request.qualityScore,
            transcriptionEnqueued: true,
            dedupDecision: "primary"
        )
    }

    func fetchCaptureSession(endpoint: ServerEndpoint, sessionID: String) async throws -> CaptureSessionDTO {
        _ = endpoint
        return CaptureSessionDTO(id: sessionID, status: "recording", isPrimary: true)
    }

    func promoteMeeting(
        endpoint: ServerEndpoint,
        meetingID: String,
        request: PromoteMeetingRequest
    ) async throws -> PromotedMeetingDTO {
        _ = endpoint
        return PromotedMeetingDTO(
            id: "mtg_team_01",
            spaceID: request.targetSpaceID,
            spaceSlug: request.targetSpaceSlug,
            status: "promoted",
            promotedFromMeetingID: meetingID
        )
    }
}

/// Zero-prompt biometric stub succeeding deterministically during `--uitest-hermetic`.
struct HermeticBiometricAuth: BiometricAuthProtocol, Sendable {
    func capability() async -> BiometricCapability { .faceID }
    func authenticate(reason: String) async throws -> Bool {
        _ = reason
        return true
    }
}

/// Zero-browser OIDC stub for `--uitest-hermetic`.
struct HermeticOIDCLauncher: OIDCAuthLauncherProtocol, Sendable {
    func authenticate(baseURL: String, providerSlug: String, callbackScheme: String) async throws -> OIDCAuthResult {
        _ = (baseURL, providerSlug, callbackScheme)
        return OIDCAuthResult(code: "hermetic_code", state: "hermetic_state", codeVerifier: "hermetic_verifier")
    }
}
