import Foundation

// MARK: - Logging & Biometrics & SPKI Supporting Types

public enum SafeLogLevel: String, Sendable, Equatable, Hashable {
    case debug
    case info
    case notice
    case warning
    case error
}

public enum BiometricCapability: String, Sendable, Equatable, Hashable {
    case none
    case faceID
    case touchID
    case opticID
}

public struct OIDCAuthResult: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let code: String
    public let state: String?
    public let codeVerifier: String

    public init(code: String, state: String? = nil, codeVerifier: String) {
        self.code = code
        self.state = state
        self.codeVerifier = codeVerifier
    }

    public var description: String {
        "OIDCAuthResult(code=[REDACTED], state=\(state == nil ? "nil" : "[PRESENT]"), codeVerifier=[REDACTED])"
    }
}

public struct SPKIPinRecord: Sendable, Codable, Equatable, Hashable {
    public let serverID: String
    public let host: String
    public let sha256Pins: Set<String>

    public init(serverID: String, host: String, sha256Pins: Set<String>) {
        self.serverID = serverID
        self.host = host
        self.sha256Pins = sha256Pins
    }
}

// MARK: - Layer 1 Abstraction Protocols (Consumed by Features without Infrastructure Imports)

/// Hardware-backed per-server credential storage (`FDBSecurity.KeychainStore`).
public protocol CredentialVaultProtocol: Sendable {
    func saveCredentials(_ credentials: ServerCredentials, for serverID: String) async throws
    func readCredentials(for serverID: String) async throws -> ServerCredentials?
    func saveBearerToken(_ token: String, for serverID: String) async throws
    func readBearerToken(for serverID: String) async throws -> String?
    func saveSessionCookie(_ cookie: String, for serverID: String) async throws
    func readSessionCookie(for serverID: String) async throws -> String?
    func saveSPKIPins(_ pins: Set<String>, for serverID: String) async throws
    func readSPKIPins(for serverID: String) async throws -> Set<String>
    func clearServer(_ serverID: String) async throws
}

/// Full FDBase L2 HTTP API client contract (`FDBNetworking`).
public protocol FDBAPIClientProtocol: Sendable {
    // Discovery & Shell
    func fetchHealth(baseURL: String) async throws -> ServerHealthResponse
    func fetchCapabilities(baseURL: String, ifNoneMatch: String?) async throws -> CachedResponse<ServerCapabilities>
    func fetchShellBootstrap(endpoint: ServerEndpoint, ifNoneMatch: String?) async throws -> CachedResponse<ShellBootstrap>
    func fetchBrand(endpoint: ServerEndpoint) async throws -> BrandConfig

    // Authentication & Sessions
    func login(endpoint: ServerEndpoint, request: LoginRequest) async throws -> LoginResponse
    func fetchAuthMe(endpoint: ServerEndpoint) async throws -> ShellAuthMe
    func listAuthSessions(endpoint: ServerEndpoint) async throws -> [SessionInfo]
    func revokeAuthSession(endpoint: ServerEndpoint, sessionID: String) async throws -> Bool
    func logout(endpoint: ServerEndpoint) async throws -> Bool
    func previewPairCode(baseURL: String, code: String) async throws -> PairCodePreview
    func redeemPairCode(baseURL: String, request: PairCodeRedeemRequest) async throws -> PairCodeRedeemResponse
    func listOIDCProviders(baseURL: String) async throws -> [OIDCProvider]
    func exchangeDesktopOIDCCode(baseURL: String, request: DesktopExchangeRequest) async throws -> LoginResponse

    // Spaces, Files & Search
    func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary]
    func fetchSpaceTree(endpoint: ServerEndpoint, spaceSlug: String, path: String?) async throws -> [FileTreeNode]
    func fetchSpaceFile(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> FileContent
    func downloadSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String,
        maxBytes: Int
    ) async throws -> SpaceBinaryFile
    func search(endpoint: ServerEndpoint, query: String, spaceSlug: String?, limit: Int?) async throws -> [SearchHit]

    // Conversations (proxied via /api/v1/ext/routes/workspace-hub-chat/*)
    func listConversations(endpoint: ServerEndpoint, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ConversationSummary]
    func createConversation(endpoint: ServerEndpoint, request: CreateConversationRequest) async throws -> ConversationSummary
    func fetchUnreadSummary(endpoint: ServerEndpoint, spaceSlug: String?) async throws -> ConversationUnreadSummary
    func listMessages(endpoint: ServerEndpoint, conversationID: String, afterSeq: Int64?, limit: Int?) async throws -> [ChatMessage]
    func sendMessage(endpoint: ServerEndpoint, conversationID: String, request: SendMessageRequest) async throws -> SendMessageResult
    func triggerConversationAgentRun(
        endpoint: ServerEndpoint,
        conversationID: String,
        request: TriggerAgentRunRequest
    ) async throws -> TriggerAgentRunResult
    func stopConversation(endpoint: ServerEndpoint, conversationID: String) async throws -> Bool
    func markConversationRead(endpoint: ServerEndpoint, conversationID: String, lastReadSeq: Int64) async throws -> Bool

    // Host Layer 1/2 Headless Agent Run API (/api/v1/agent/runs)
    func createAgentRun(endpoint: ServerEndpoint, request: CreateAgentRunRequest) async throws -> StartAgentRunResult
    func listAgentRuns(
        endpoint: ServerEndpoint,
        spaceID: String?,
        spaceSlug: String?,
        conversationID: String?,
        status: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [HeadlessAgentRun]
    func getAgentRun(endpoint: ServerEndpoint, runID: String) async throws -> AgentRunDetail
    func cancelAgentRun(endpoint: ServerEndpoint, runID: String, reason: String?) async throws -> CancelAgentRunResult

    // HITL Approvals
    func listApprovals(endpoint: ServerEndpoint, status: String?, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ApprovalItem]
    func fetchApprovalCount(endpoint: ServerEndpoint, status: String?, spaceSlug: String?) async throws -> ApprovalCountSummary
    func fetchApproval(endpoint: ServerEndpoint, approvalID: String) async throws -> ApprovalItem
    func fetchApprovalTimeline(endpoint: ServerEndpoint, approvalID: String) async throws -> [ApprovalTimelineEntry]
    func decideApproval(
        endpoint: ServerEndpoint,
        approvalID: String,
        decision: ApprovalDecision,
        idempotencyKey: String
    ) async throws -> DecideApprovalResponse

    // Dashboard & Extensions
    func fetchDashboardOverview(endpoint: ServerEndpoint, days: Int?, spaceSlug: String?) async throws -> DashboardOverview
    func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest

    // Dynamic Plugin Tone IR & Interactive Actions
    func fetchToneIRDocument(
        endpoint: ServerEndpoint,
        toneIREndpointPath: String,
        expectedExtensionID: String?
    ) async throws -> Data
    func executeOntologyAction(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        actionType: String,
        request: OntologyActionExecuteRequest
    ) async throws -> OntologyActionExecuteResponse
    func invokeExtensionRoute(
        endpoint: ServerEndpoint,
        slug: String,
        path: String,
        method: String,
        queryItems: [URLQueryItem],
        bodyData: Data?,
        idempotencyKey: String?,
        extraHeaders: [String: String]
    ) async throws -> Data
}

public extension FDBAPIClientProtocol {
    func downloadSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String,
        maxBytes: Int
    ) async throws -> SpaceBinaryFile {
        throw FDBAppError.unexpected(typeName: "UnimplementedSpaceDownloadAPI", detail: "downloadSpaceFile")
    }

    func downloadSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String
    ) async throws -> SpaceBinaryFile {
        try await downloadSpaceFile(
            endpoint: endpoint,
            spaceSlug: spaceSlug,
            path: path,
            maxBytes: SpaceMediaSafetyPolicy.defaultMaxPreviewBytes
        )
    }

    func triggerConversationAgentRun(
        endpoint: ServerEndpoint,
        conversationID: String,
        request: TriggerAgentRunRequest
    ) async throws -> TriggerAgentRunResult {
        throw FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceHubChat)
    }

    func createAgentRun(
        endpoint: ServerEndpoint,
        request: CreateAgentRunRequest
    ) async throws -> StartAgentRunResult {
        throw FDBAppError.unexpected(typeName: "UnimplementedAgentRunAPI", detail: "createAgentRun")
    }

    func listAgentRuns(
        endpoint: ServerEndpoint,
        spaceID: String?,
        spaceSlug: String?,
        conversationID: String?,
        status: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [HeadlessAgentRun] {
        []
    }

    func getAgentRun(endpoint: ServerEndpoint, runID: String) async throws -> AgentRunDetail {
        throw FDBAppError.unexpected(typeName: "UnimplementedAgentRunAPI", detail: "getAgentRun")
    }

    func cancelAgentRun(
        endpoint: ServerEndpoint,
        runID: String,
        reason: String?
    ) async throws -> CancelAgentRunResult {
        CancelAgentRunResult(run: HeadlessAgentRun(id: runID, status: "canceled"), canceled: true)
    }

    func fetchToneIRDocument(
        endpoint: ServerEndpoint,
        toneIREndpointPath: String,
        expectedExtensionID: String?
    ) async throws -> Data {
        switch ToneIREndpointValidator.validate(toneIREndpointPath, expectedExtensionID: expectedExtensionID) {
        case let .invalid(reason):
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid tone_ir_endpoint",
                    detail: reason
                )
            )
        case let .valid(route):
            return try await invokeExtensionRoute(
                endpoint: endpoint,
                slug: route.slug,
                path: route.subpath,
                method: "GET",
                queryItems: route.queryParams.map { URLQueryItem(name: $0.name, value: $0.value) },
                bodyData: nil,
                idempotencyKey: nil,
                extraHeaders: [:]
            )
        }
    }

    func executeOntologyAction(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        actionType: String,
        request: OntologyActionExecuteRequest
    ) async throws -> OntologyActionExecuteResponse {
        throw FDBAppError.unexpected(typeName: "UnimplementedOntologyActionAPI", detail: "executeOntologyAction")
    }

    func invokeExtensionRoute(
        endpoint: ServerEndpoint,
        slug: String,
        path: String,
        method: String,
        queryItems: [URLQueryItem],
        bodyData: Data?,
        idempotencyKey: String?,
        extraHeaders: [String: String]
    ) async throws -> Data {
        throw FDBAppError.pluginUnavailable(slug: slug, detail: "invokeExtensionRoute_unimplemented")
    }
}

/// Native `URLSession.bytes` SSE streaming client contract (`FDBNetworking`).
public protocol FDBSSEClientProtocol: Sendable {
    func streamConversationEvents(
        endpoint: ServerEndpoint,
        conversationID: String,
        afterSeq: Int64?,
        runID: String?
    ) -> AsyncThrowingStream<SSEFrame, any Error>

    func streamAuthEvents(
        endpoint: ServerEndpoint,
        lastEventID: String?
    ) -> AsyncThrowingStream<SSEFrame, any Error>
}

/// Per-server offline read snapshot cache and guarded draft outbox (`FDBPersistence`).
public protocol OfflineCacheStoreProtocol: Sendable {
    func clearServerCache(serverID: String) async throws

    // Server profiles
    func upsertServerProfile(_ profile: ServerProfile) async throws
    func listServerProfiles() async throws -> [ServerProfile]
    func getActiveServerProfile() async throws -> ServerProfile?
    func setActiveServer(serverID: String) async throws
    func removeServerProfile(serverID: String) async throws

    // Spaces
    func cacheSpaces(_ spaces: [SpaceSummary], for serverID: String) async throws
    func readSpaces(for serverID: String) async throws -> [SpaceSummary]

    // Conversations & Messages
    func cacheConversations(_ conversations: [ConversationSummary], for serverID: String) async throws
    func readConversations(for serverID: String) async throws -> [ConversationSummary]
    func cacheMessages(_ messages: [ChatMessage], conversationID: String, for serverID: String) async throws
    func readMessages(conversationID: String, for serverID: String) async throws -> [ChatMessage]

    // Approvals
    func cacheApprovals(_ approvals: [ApprovalItem], for serverID: String) async throws
    func readApprovals(for serverID: String) async throws -> [ApprovalItem]

    // Brand
    func cacheBrand(_ brand: BrandConfig, etag: String?, for serverID: String) async throws
    func readBrand(for serverID: String) async throws -> BrandConfig?

    // Guarded draft outbox (never high-risk HITL approvals)
    func enqueueOutboxMutation(_ mutation: OutboxMutation) async throws
    func listPendingOutboxMutations(for serverID: String) async throws -> [OutboxMutation]
    func recordOutboxFailure(idempotencyKey: String, lastError: String?) async throws
    func removeOutboxMutation(idempotencyKey: String) async throws
}

/// System browser OIDC PKCE launcher (`ASWebAuthenticationSession` in `FDBSecurity`).
public protocol OIDCAuthLauncherProtocol: Sendable {
    func authenticate(
        baseURL: String,
        providerSlug: String,
        callbackScheme: String
    ) async throws -> OIDCAuthResult
}

/// Face ID / Touch ID local authentication guard (`LAContext` in `FDBSecurity`).
public protocol BiometricAuthProtocol: Sendable {
    func capability() async -> BiometricCapability
    func authenticate(reason: String) async throws -> Bool
}

/// Redacted OSLog logger abstraction (`FDBSecurity`).
public protocol SafeLoggerProtocol: Sendable {
    func log(_ level: SafeLogLevel, category: String, message: String)
}

/// Maps a host's last recorded TLS/SPKI challenge rejection into a domain `FDBAppError`
/// without requiring consumers (such as `FDBVoiceCapture`) to import `FDBSecurity`.
public typealias TLSErrorResolver = @Sendable (_ host: String) -> FDBAppError?

/// TLS SPKI SHA-256 pin registrar for private-LAN self-signed servers (`FDBSecurity`).
public protocol SPKIPinRegistrarProtocol: Sendable {
    func registerPins(_ pins: Set<String>, for serverID: String, host: String) async throws
    func pins(for serverID: String) async throws -> Set<String>
    func clearPins(for serverID: String) async throws
}

/// Zero-FOUC non-sensitive appearance preference store (light/dark/system + cached brand summary).
public protocol ThemePreferenceStoreProtocol: Sendable {
    func loadThemeMode() async -> ThemeMode
    func saveThemeMode(_ mode: ThemeMode) async
    func loadThemeModeSync() -> ThemeMode
    func loadCachedBrandSync(for serverID: String?) -> BrandConfig?
    func saveCachedBrandSync(_ brand: BrandConfig?, for serverID: String?)
}

public extension ThemePreferenceStoreProtocol {
    func loadThemeModeSync() -> ThemeMode {
        .system
    }

    func loadCachedBrandSync(for serverID: String?) -> BrandConfig? {
        _ = serverID
        return nil
    }

    func saveCachedBrandSync(_ brand: BrandConfig?, for serverID: String?) {
        _ = (brand, serverID)
    }
}
