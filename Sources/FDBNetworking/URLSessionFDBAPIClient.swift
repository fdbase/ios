import FDBCore
import FDBSecurity
import Foundation

/// Zero-dependency native `URLSession` implementation of ``FDBAPIClientProtocol``
/// with full live `fdbased` wire-parity:
/// - Explicit `User-Agent: FDBase-iOS/0.1.0 (iOS; Apple)` on every request.
/// - Session cookie preference on `/api/v1/auth/sessions*` and `/api/v1/auth/logout`.
/// - `Set-Cookie: fdbase_session=...` capture on login, pair-code redeem, and desktop exchange.
/// - Header-only `Idempotency-Key` on `POST /api/v1/approvals/{id}/decide`.
/// - `ETag` / `If-None-Match` (`304 Not Modified`) caching on `/capabilities` & `/shell/bootstrap`.
/// - Automatic `404`/`405` parallel fallback for `/api/v1/shell/bootstrap`.
/// - Single-flight 401 gate via ``UnauthorizedCoordinator``.
public final class URLSessionFDBAPIClient: FDBAPIClientProtocol, Sendable {
    public static let defaultUserAgent = "FDBase-iOS/0.1.0 (iOS; Apple)"
    public static let sessionCookieName = "fdbase_session"

    private let session: URLSession
    private let credentialVault: any CredentialVaultProtocol
    private let pinningDelegate: SPKIPinningDelegate?
    private let unauthorizedCoordinator: UnauthorizedCoordinator
    private let userAgent: String
    private let logger: any SafeLoggerProtocol

    public init(
        session: URLSession? = nil,
        credentialVault: any CredentialVaultProtocol,
        pinningDelegate: SPKIPinningDelegate? = nil,
        unauthorizedCoordinator: UnauthorizedCoordinator = UnauthorizedCoordinator(),
        userAgent: String = URLSessionFDBAPIClient.defaultUserAgent,
        logger: any SafeLoggerProtocol = SafeLogger()
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: config, delegate: pinningDelegate, delegateQueue: nil)
        }
        self.credentialVault = credentialVault
        self.pinningDelegate = pinningDelegate
        self.unauthorizedCoordinator = unauthorizedCoordinator
        self.userAgent = userAgent
        self.logger = logger
    }

    // MARK: - Discovery & Shell

    public func fetchHealth(baseURL: String) async throws -> ServerHealthResponse {
        try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "health"],
            method: "GET"
        ) { data, _ in
            try Self.makeDecoder().decode(ServerHealthResponse.self, from: data)
        }
    }

    public func fetchCapabilities(
        baseURL: String,
        ifNoneMatch: String?
    ) async throws -> CachedResponse<ServerCapabilities> {
        let outcome = try await executeConditional(
            endpoint: nil,
            baseURL: baseURL,
            pathSegments: ["api", "v1", "capabilities"],
            ifNoneMatch: ifNoneMatch,
            type: ServerCapabilities.self
        )
        switch outcome {
        case let .success(cached):
            return cached
        case let .httpFailure(_, error):
            throw error
        }
    }

    /// Evaluates version skew against `ServerCapabilities` and throws
    /// `FDBAppError.versionHardBlocked` when below `hard_block_below`.
    public func evaluateVersionSkew(
        clientVersion: String,
        capabilities: ServerCapabilities
    ) throws -> VersionSkewState {
        let state = VersionSkewEvaluator.evaluate(
            clientVersion: clientVersion,
            capabilities: capabilities
        )
        if case let .hardBlock(client, required) = state {
            throw FDBAppError.versionHardBlocked(clientVersion: client, requiredVersion: required)
        }
        return state
    }

    public func fetchShellBootstrap(
        endpoint: ServerEndpoint,
        ifNoneMatch: String?
    ) async throws -> CachedResponse<ShellBootstrap> {
        let outcome = try await executeConditional(
            endpoint: endpoint,
            baseURL: endpoint.baseURL,
            pathSegments: ["api", "v1", "shell", "bootstrap"],
            ifNoneMatch: ifNoneMatch,
            type: ShellBootstrap.self
        )
        switch outcome {
        case let .success(cached):
            return cached
        case let .httpFailure(status, error):
            if status == 404 || status == 405 {
                logger.log(.info, category: "FDBNetworking", message: "shell/bootstrap returned \(status); running parallel fallback")
                return try await fallbackShellBootstrap(endpoint: endpoint)
            }
            throw error
        }
    }

    public func fetchBrand(endpoint: ServerEndpoint) async throws -> BrandConfig {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "brand"],
            method: "GET"
        ) { data, _ in
            try Self.makeDecoder().decode(BrandConfig.self, from: data)
        }
    }

    // MARK: - Authentication & Sessions

    public func login(endpoint: ServerEndpoint, request: LoginRequest) async throws -> LoginResponse {
        let bodyData = try Self.makeEncoder().encode(request)
        return try await executeUnauthenticated(
            baseURL: endpoint.baseURL,
            pathSegments: ["api", "v1", "auth", "login"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, response in
            let parsed = try Self.makeDecoder().decode(LoginResponse.self, from: data)
            let cookie = Self.extractSessionCookie(from: response)
            return parsed.withSessionCookie(cookie)
        }
    }

    public func fetchAuthMe(endpoint: ServerEndpoint) async throws -> ShellAuthMe {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "me"],
            method: "GET"
        ) { data, _ in
            try Self.makeDecoder().decode(ShellAuthMe.self, from: data)
        }
    }

    public func listAuthSessions(endpoint: ServerEndpoint) async throws -> [SessionInfo] {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "sessions"],
            method: "GET",
            preferSessionCookie: true
        ) { data, _ in
            try Self.decodeListEnvelope(SessionInfo.self, from: data, envelopeKeys: ["items", "sessions"])
        }
    }

    public func revokeAuthSession(endpoint: ServerEndpoint, sessionID: String) async throws -> Bool {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "sessions", sessionID],
            method: "DELETE",
            preferSessionCookie: true
        ) { data, _ in
            Self.parseBooleanFlag(from: data, key: "deleted", defaultValue: true)
        }
    }

    /// Revokes all sessions other than the current session (`POST /api/v1/auth/sessions/revoke-others`).
    /// Prefers `Cookie: fdbase_session=...` as required by live `fdbased`.
    public func revokeOtherAuthSessions(endpoint: ServerEndpoint) async throws -> Bool {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "sessions", "revoke-others"],
            method: "POST",
            bodyData: Data("{}".utf8),
            preferSessionCookie: true
        ) { data, _ in
            Self.parseBooleanFlag(from: data, key: "ok", defaultValue: true)
        }
    }

    public func logout(endpoint: ServerEndpoint) async throws -> Bool {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "logout"],
            method: "POST",
            bodyData: Data("{}".utf8),
            preferSessionCookie: true
        ) { data, _ in
            Self.parseBooleanFlag(from: data, key: "ok", defaultValue: true)
        }
    }

    public func previewPairCode(baseURL: String, code: String) async throws -> PairCodePreview {
        let bodyData = try Self.makeEncoder().encode(PairCodePreviewRequest(code: code))
        return try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "pair-codes", "preview"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, _ in
            try Self.makeDecoder().decode(PairCodePreview.self, from: data)
        }
    }

    public func redeemPairCode(
        baseURL: String,
        request: PairCodeRedeemRequest
    ) async throws -> PairCodeRedeemResponse {
        let bodyData = try Self.makeEncoder().encode(request)
        return try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "pair-codes", "redeem"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, response in
            let result = try Self.makeDecoder().decode(PairCodeRedeemResult.self, from: data)
            let cookie = Self.extractSessionCookie(from: response)
            return PairCodeRedeemResponse(result: result, sessionCookie: cookie)
        }
    }

    public func listOIDCProviders(baseURL: String) async throws -> [OIDCProvider] {
        try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "oidc", "providers"],
            method: "GET"
        ) { data, _ in
            try Self.decodeListEnvelope(OIDCProvider.self, from: data, envelopeKeys: ["items", "providers"])
        }
    }

    public func exchangeDesktopOIDCCode(
        baseURL: String,
        request: DesktopExchangeRequest
    ) async throws -> LoginResponse {
        let bodyData = try Self.makeEncoder().encode(request)
        return try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "desktop", "exchange"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, response in
            let parsed = try Self.makeDecoder().decode(LoginResponse.self, from: data)
            let cookie = Self.extractSessionCookie(from: response)
            return parsed.withSessionCookie(cookie)
        }
    }

    // MARK: - Spaces, Files & Search

    public func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary] {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "spaces"],
            method: "GET"
        ) { data, _ in
            try Self.decodeListEnvelope(SpaceSummary.self, from: data, envelopeKeys: ["items", "entries"])
        }
    }

    public func fetchSpaceTree(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String?
    ) async throws -> [FileTreeNode] {
        var query: [URLQueryItem] = []
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query.append(URLQueryItem(name: "path", value: path))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "spaces", spaceSlug, "tree"],
            method: "GET",
            queryItems: query
        ) { data, _ in
            try Self.decodeListEnvelope(FileTreeNode.self, from: data, envelopeKeys: ["entries", "items"])
        }
    }

    public func fetchSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String
    ) async throws -> FileContent {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "spaces", spaceSlug, "file"],
            method: "GET",
            queryItems: [URLQueryItem(name: "path", value: path)]
        ) { data, response in
            let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            let rawText = String(data: data, encoding: .utf8) ?? ""
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if contentType.contains("json") || trimmed.hasPrefix("{") {
                let decoded = try Self.makeDecoder().decode(FileContent.self, from: data)
                let resolvedPath = decoded.path.isEmpty ? path : decoded.path
                let resolvedName = decoded.name ?? resolvedPath.split(separator: "/").last.map(String.init)
                return FileContent(
                    path: resolvedPath,
                    name: resolvedName,
                    content: decoded.content,
                    mimeType: decoded.mimeType,
                    sizeBytes: decoded.sizeBytes,
                    etag: decoded.etag ?? response.value(forHTTPHeaderField: "ETag"),
                    updatedAt: decoded.updatedAt
                )
            }
            let mime = contentType.split(separator: ";").first.map(String.init)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "text/plain"
            return FileContent(
                path: path,
                name: path.split(separator: "/").last.map(String.init),
                content: rawText,
                mimeType: mime,
                sizeBytes: Int64(data.count),
                etag: response.value(forHTTPHeaderField: "ETag"),
                updatedAt: nil
            )
        }
    }

    public func downloadSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String,
        maxBytes: Int
    ) async throws -> SpaceBinaryFile {
        let safeSlug = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        guard let normalizedPath = SpaceMediaSafetyPolicy.normalizeSpacePath(path) else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid file path",
                    detail: "unsafe_space_file_path"
                )
            )
        }
        let effectiveMaxBytes = max(1, maxBytes)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "spaces", safeSlug, "download"],
            method: "GET",
            queryItems: [URLQueryItem(name: "path", value: normalizedPath)],
            extraHeaders: ["Accept": "image/*, application/pdf, application/octet-stream, */*;q=0.1"]
        ) { data, response in
            if data.count > effectiveMaxBytes {
                throw FDBAppError.problem(
                    ProblemDetail(
                        code: "payload_too_large",
                        status: 413,
                        title: "File exceeds preview limit",
                        detail: "binary_preview_size_limit_exceeded"
                    )
                )
            }
            let mime = SpaceMediaSafetyPolicy.normalizedMimeType(
                response.value(forHTTPHeaderField: "Content-Type")
            ) ?? "application/octet-stream"
            let fileName = normalizedPath.split(separator: "/").last.map(String.init) ?? normalizedPath
            return SpaceBinaryFile(
                path: normalizedPath,
                name: fileName,
                data: data,
                mimeType: mime,
                sizeBytes: Int64(data.count),
                etag: response.value(forHTTPHeaderField: "ETag")
            )
        }
    }

    public func search(
        endpoint: ServerEndpoint,
        query: String,
        spaceSlug: String?,
        limit: Int?
    ) async throws -> [SearchHit] {
        var items = [URLQueryItem(name: "q", value: query)]
        if let spaceSlug, !spaceSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "space", value: spaceSlug))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "search"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(SearchHit.self, from: data, envelopeKeys: ["items", "entries"])
        }
    }

    // MARK: - Conversations (workspace-hub-chat Plugin Proxy)

    /// Discovers whether the optional `workspace-hub-chat` plugin is installed and active
    /// on the connected FDBase server via `GET /api/v1/extensions/ui-manifest`.
    public func discoverWorkspaceHubChatAvailable(endpoint: ServerEndpoint) async throws -> Bool {
        let manifest = try await fetchUIManifest(endpoint: endpoint)
        return manifest.isWorkspaceHubChatAvailable()
    }

    public func listConversations(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [ConversationSummary] {
        var items: [URLQueryItem] = []
        if let spaceSlug, !spaceSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let offset {
            items.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations"
        )
        return try await executeHubChatCollection(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(
                ConversationSummary.self,
                from: data,
                envelopeKeys: ["conversations", "items", "entries"]
            )
        }
    }

    public func createConversation(
        endpoint: ServerEndpoint,
        request: CreateConversationRequest
    ) async throws -> ConversationSummary {
        let bodyData = try Self.makeEncoder().encode(request)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations"
        )
        return try await executeHubChatCollection(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.makeDecoder().decode(ConversationSummary.self, from: data)
        }
    }

    public func fetchUnreadSummary(
        endpoint: ServerEndpoint,
        spaceSlug: String?
    ) async throws -> ConversationUnreadSummary {
        var items: [URLQueryItem] = []
        if let spaceSlug, !spaceSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/unread-summary"
        )
        return try await executeHubChatCollection(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.makeDecoder().decode(ConversationUnreadSummary.self, from: data)
        }
    }

    public func listMessages(
        endpoint: ServerEndpoint,
        conversationID: String,
        afterSeq: Int64?,
        limit: Int?
    ) async throws -> [ChatMessage] {
        let safeID = try Self.validateSinglePathSegment(conversationID, fieldName: "conversation_id")
        var items: [URLQueryItem] = []
        if let afterSeq {
            items.append(URLQueryItem(name: "after_seq", value: String(afterSeq)))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/\(safeID)/messages"
        )
        return try await executeHubChatItem(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "GET",
            queryItems: items
        ) { data, _ in
            let decoded = try Self.decodeListEnvelope(
                ChatMessage.self,
                from: data,
                envelopeKeys: ["messages", "items"]
            )
            return decoded.map { msg in
                guard msg.conversationID.isEmpty else { return msg }
                return ChatMessage(
                    id: msg.id,
                    conversationID: safeID,
                    role: msg.role,
                    content: msg.content,
                    thinking: msg.thinking,
                    toolCalls: msg.toolCalls,
                    createdAt: msg.createdAt,
                    runID: msg.runID,
                    isStreaming: msg.isStreaming,
                    seq: msg.seq
                )
            }
        }
    }

    public func sendMessage(
        endpoint: ServerEndpoint,
        conversationID: String,
        request: SendMessageRequest
    ) async throws -> SendMessageResult {
        let safeID = try Self.validateSinglePathSegment(conversationID, fieldName: "conversation_id")
        let bodyData = try Self.makeEncoder().encode(request)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/\(safeID)/messages"
        )
        return try await executeHubChatItem(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            if data.isEmpty {
                return SendMessageResult()
            }
            let decoded = try Self.makeDecoder().decode(SendMessageResult.self, from: data)
            if let userMsg = decoded.userMessage, userMsg.conversationID.isEmpty {
                let patched = ChatMessage(
                    id: userMsg.id,
                    conversationID: safeID,
                    role: userMsg.role,
                    content: userMsg.content,
                    thinking: userMsg.thinking,
                    toolCalls: userMsg.toolCalls,
                    createdAt: userMsg.createdAt,
                    runID: userMsg.runID,
                    isStreaming: userMsg.isStreaming,
                    seq: userMsg.seq
                )
                return SendMessageResult(
                    conversation: decoded.conversation,
                    run: decoded.run,
                    userMessage: patched,
                    lastSeq: decoded.lastSeq
                )
            }
            return decoded
        }
    }

    public func triggerConversationAgentRun(
        endpoint: ServerEndpoint,
        conversationID: String,
        request: TriggerAgentRunRequest
    ) async throws -> TriggerAgentRunResult {
        let safeID = try Self.validateSinglePathSegment(conversationID, fieldName: "conversation_id")
        let bodyData = try Self.makeEncoder().encode(request)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/\(safeID)/trigger-run"
        )
        return try await executeHubChatItem(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            let decoded = try Self.makeDecoder().decode(TriggerAgentRunResult.self, from: data)
            if let msg = decoded.message, msg.conversationID.isEmpty {
                let patched = ChatMessage(
                    id: msg.id,
                    conversationID: safeID,
                    role: msg.role,
                    content: msg.content,
                    thinking: msg.thinking,
                    toolCalls: msg.toolCalls,
                    createdAt: msg.createdAt,
                    runID: msg.runID ?? decoded.run.id,
                    isStreaming: msg.isStreaming,
                    seq: msg.seq
                )
                return TriggerAgentRunResult(
                    run: decoded.run,
                    visibilityScope: decoded.visibilityScope,
                    message: patched
                )
            }
            return decoded
        }
    }

    public func stopConversation(endpoint: ServerEndpoint, conversationID: String) async throws -> Bool {
        let safeID = try Self.validateSinglePathSegment(conversationID, fieldName: "conversation_id")
        let bodyData = try Self.makeEncoder().encode(StopConversationBody(reason: "user_canceled"))
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/\(safeID)/stop"
        )
        return try await executeHubChatItem(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            Self.parseAnyBooleanFlag(from: data, keys: ["all_stopped", "aborted", "canceled"], defaultValue: true)
        }
    }

    public func markConversationRead(
        endpoint: ServerEndpoint,
        conversationID: String,
        lastReadSeq: Int64
    ) async throws -> Bool {
        let safeID = try Self.validateSinglePathSegment(conversationID, fieldName: "conversation_id")
        let payload = MarkReadBody(lastReadSeq: lastReadSeq)
        let bodyData = try Self.makeEncoder().encode(payload)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/\(safeID)/read"
        )
        return try await executeHubChatItem(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { _, _ in
            true
        }
    }

    // MARK: - Host Layer 1/2 Headless Agent Run API (/api/v1/agent/runs)

    public func createAgentRun(
        endpoint: ServerEndpoint,
        request: CreateAgentRunRequest
    ) async throws -> StartAgentRunResult {
        let bodyData = try Self.makeEncoder().encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "agent", "runs"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.makeDecoder().decode(StartAgentRunResult.self, from: data)
        }
    }

    public func listAgentRuns(
        endpoint: ServerEndpoint,
        spaceID: String?,
        spaceSlug: String?,
        conversationID: String?,
        status: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [HeadlessAgentRun] {
        var items: [URLQueryItem] = []
        if let spaceID = Self.nonBlank(spaceID) {
            items.append(URLQueryItem(name: "space_id", value: spaceID))
        }
        if let spaceSlug = Self.nonBlank(spaceSlug) {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        if let conversationID = Self.nonBlank(conversationID) {
            items.append(URLQueryItem(name: "conversation_id", value: conversationID))
        }
        if let status = Self.nonBlank(status) {
            items.append(URLQueryItem(name: "status", value: status))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let offset {
            items.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "agent", "runs"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(HeadlessAgentRun.self, from: data, envelopeKeys: ["items", "runs"])
        }
    }

    public func getAgentRun(endpoint: ServerEndpoint, runID: String) async throws -> AgentRunDetail {
        let safeRunID = try Self.validateSinglePathSegment(runID, fieldName: "run_id")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "agent", "runs", safeRunID],
            method: "GET"
        ) { data, _ in
            try Self.makeDecoder().decode(AgentRunDetail.self, from: data)
        }
    }

    public func cancelAgentRun(
        endpoint: ServerEndpoint,
        runID: String,
        reason: String?
    ) async throws -> CancelAgentRunResult {
        let safeRunID = try Self.validateSinglePathSegment(runID, fieldName: "run_id")
        let body = CancelAgentRunBody(reason: Self.nonBlank(reason))
        let bodyData = try Self.makeEncoder().encode(body)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "agent", "runs", safeRunID, "cancel"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.makeDecoder().decode(CancelAgentRunResult.self, from: data)
        }
    }

    // MARK: - HITL Approvals

    public func listApprovals(
        endpoint: ServerEndpoint,
        status: String?,
        spaceSlug: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [ApprovalItem] {
        var items: [URLQueryItem] = []
        if let status, !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "status", value: status))
        }
        if let spaceSlug, !spaceSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let offset {
            items.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(ApprovalItem.self, from: data, envelopeKeys: ["items", "entries"])
        }
    }

    public func fetchApprovalCount(
        endpoint: ServerEndpoint,
        status: String?,
        spaceSlug: String?
    ) async throws -> ApprovalCountSummary {
        var items: [URLQueryItem] = []
        if let status, !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "status", value: status))
        }
        if let spaceSlug, !spaceSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", "count"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.makeDecoder().decode(ApprovalCountSummary.self, from: data)
        }
    }

    public func fetchApproval(endpoint: ServerEndpoint, approvalID: String) async throws -> ApprovalItem {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", approvalID],
            method: "GET"
        ) { data, _ in
            try Self.makeDecoder().decode(ApprovalItem.self, from: data)
        }
    }

    public func fetchApprovalTimeline(
        endpoint: ServerEndpoint,
        approvalID: String
    ) async throws -> [ApprovalTimelineEntry] {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", approvalID, "timeline"],
            method: "GET"
        ) { data, _ in
            let decoded = try Self.decodeListEnvelope(
                ApprovalTimelineEntry.self,
                from: data,
                envelopeKeys: ["items", "entries"]
            )
            return decoded.map { entry in
                guard entry.approvalID.isEmpty else { return entry }
                return ApprovalTimelineEntry(
                    id: entry.id,
                    approvalID: approvalID,
                    actorName: entry.actorName,
                    action: entry.action,
                    humanAction: entry.humanAction,
                    note: entry.note,
                    createdAt: entry.createdAt
                )
            }
        }
    }

    public func decideApproval(
        endpoint: ServerEndpoint,
        approvalID: String,
        decision: ApprovalDecision,
        idempotencyKey: String
    ) async throws -> DecideApprovalResponse {
        let trimmedKey = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Missing Idempotency-Key",
                    detail: "Idempotency-Key header is required for approval decisions"
                )
            )
        }
        // ApprovalDecision intentionally omits idempotency_key from JSON body because live fdbased
        // Huma strict schema rejects unknown body properties; send strictly in HTTP header.
        let bodyData = try Self.makeEncoder().encode(decision)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", approvalID, "decide"],
            method: "POST",
            bodyData: bodyData,
            extraHeaders: ["Idempotency-Key": trimmedKey]
        ) { data, _ in
            if data.isEmpty {
                return DecideApprovalResponse()
            }
            let decoded = try Self.makeDecoder().decode(DecideApprovalResponse.self, from: data)
            return DecideApprovalResponse(
                id: decoded.id ?? decoded.approval?.id,
                status: decoded.status ?? decoded.approval?.status,
                approval: decoded.approval
            )
        }
    }

    // MARK: - Dashboard & Extensions

    public func fetchDashboardOverview(
        endpoint: ServerEndpoint,
        days: Int?,
        spaceSlug: String?
    ) async throws -> DashboardOverview {
        var items: [URLQueryItem] = []
        if let days {
            items.append(URLQueryItem(name: "days", value: String(days)))
        }
        if let spaceSlug, !spaceSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "dashboard", "overview"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.makeDecoder().decode(DashboardOverview.self, from: data)
        }
    }

    public func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "extensions", "ui-manifest"],
            method: "GET"
        ) { data, _ in
            try Self.makeDecoder().decode(UIManifest.self, from: data)
        }
    }

    // MARK: - Dynamic Plugin Tone IR & Ontology Actions

    public func fetchToneIRDocument(
        endpoint: ServerEndpoint,
        toneIREndpointPath: String,
        expectedExtensionID: String? = nil
    ) async throws -> Data {
        let validated: ValidatedToneIREndpoint
        switch ToneIREndpointValidator.validate(toneIREndpointPath, expectedExtensionID: expectedExtensionID) {
        case let .valid(route):
            validated = route
        case let .invalid(reason):
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid tone_ir_endpoint",
                    detail: reason
                )
            )
        }

        let data = try await invokeExtensionRoute(
            endpoint: endpoint,
            slug: validated.slug,
            path: validated.subpath,
            method: "GET",
            queryItems: validated.queryParams.map { URLQueryItem(name: $0.name, value: $0.value) },
            bodyData: nil,
            idempotencyKey: nil,
            extraHeaders: [:]
        )

        if data.count > ToneIRDocument.maxRawBytes {
            throw FDBAppError.httpStatus(413, rawBody: "tone_ir_payload_exceeds_max_bytes")
        }
        return data
    }

    public func executeOntologyAction(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        actionType: String,
        request: OntologyActionExecuteRequest
    ) async throws -> OntologyActionExecuteResponse {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        let safeNamespace = try Self.validateSinglePathSegment(namespace, fieldName: "namespace")
        let safeActionType = try Self.validateSinglePathSegment(actionType, fieldName: "action_type")
        let bodyData = try Self.makeEncoder().encode(request)

        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: [
                "api", "v1", "ontology", "spaces", safeSpace,
                "namespaces", safeNamespace, "actions", safeActionType, "execute",
            ],
            method: "POST",
            bodyData: bodyData
        ) { data, response in
            if data.isEmpty {
                let pending = response.statusCode == 202
                return OntologyActionExecuteResponse(
                    status: pending ? "pending_approval" : "succeeded",
                    requiresApproval: pending
                )
            }
            let decoded = try Self.makeDecoder().decode(OntologyActionExecuteResponse.self, from: data)
            if response.statusCode == 202 && !decoded.isPendingApproval {
                return OntologyActionExecuteResponse(
                    executionID: decoded.executionID,
                    actionURI: decoded.actionURI,
                    namespace: decoded.namespace,
                    actionType: decoded.actionType,
                    status: "pending_approval",
                    requiresApproval: true,
                    approvalID: decoded.approvalID,
                    error: decoded.error
                )
            }
            return decoded
        }
    }

    /// Strictly validates a single dynamic URL path segment (such as `conversation_id` or `run_id`),
    /// blocking empty values, path separators, dot-segments (`..`), query/fragment delimiters,
    /// control characters, and raw or multi-encoded traversal payloads.
    public static func validateSinglePathSegment(
        _ raw: String,
        fieldName: String
    ) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid path segment",
                    detail: "\(fieldName) must be a non-empty path segment without leading/trailing whitespace"
                )
            )
        }
        var variants: [String] = [trimmed]
        var current = trimmed
        for _ in 0..<3 {
            guard let decoded = FDBDeepLinkParser.safePercentDecode(current) else {
                throw FDBAppError.problem(
                    ProblemDetail(
                        code: "validation_failed",
                        status: 422,
                        title: "Invalid path segment",
                        detail: "\(fieldName) contains malformed percent-encoding or control characters"
                    )
                )
            }
            if decoded == current {
                break
            }
            variants.append(decoded)
            current = decoded
        }
        if let extra = FDBDeepLinkParser.safePercentDecode(current), extra != current {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid path segment",
                    detail: "\(fieldName) contains excessive nested percent-encoding"
                )
            )
        }
        for candidate in variants {
            if candidate.isEmpty
                || candidate == "."
                || candidate == ".."
                || candidate.contains("/")
                || candidate.contains("\\")
                || candidate.contains("?")
                || candidate.contains("#")
                || candidate.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                throw FDBAppError.problem(
                    ProblemDetail(
                        code: "validation_failed",
                        status: 422,
                        title: "Invalid path segment",
                        detail: "\(fieldName) contains forbidden path traversal or delimiter characters"
                    )
                )
            }
        }
        return trimmed
    }

    /// Resolves and validates a canonical control-plane extension proxy route:
    /// `/api/v1/ext/routes/<slug>/<subpath>`.
    ///
    /// Rejects non-canonical plugin slugs, path traversal (`..`, `%2e%2e`, `%252e%252e`),
    /// backslashes, control characters, malformed percent-encoding, and inline query/fragment delimiters.
    public static func resolveExtensionRouteSegments(
        slug: String,
        path: String
    ) throws -> [String] {
        let trimmedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidExtensionSlug(trimmedSlug) else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid extension slug",
                    detail: "Extension slug must match ^[a-z][a-z0-9-]{0,63}$"
                )
            )
        }

        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPath.contains("?") || trimmedPath.contains("#") {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid extension route path",
                    detail: "Extension route path must not contain query or fragment delimiters"
                )
            )
        }

        var variants: [String] = [trimmedPath]
        var current = trimmedPath
        for _ in 0..<3 {
            guard let decoded = FDBDeepLinkParser.safePercentDecode(current) else {
                throw FDBAppError.problem(
                    ProblemDetail(
                        code: "validation_failed",
                        status: 422,
                        title: "Invalid extension route path",
                        detail: "Extension route path contains malformed percent-encoding or control characters"
                    )
                )
            }
            if decoded == current {
                break
            }
            variants.append(decoded)
            current = decoded
        }
        if let extra = FDBDeepLinkParser.safePercentDecode(current), extra != current {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Invalid extension route path",
                    detail: "Extension route path contains excessive nested percent-encoding"
                )
            )
        }

        for candidate in variants {
            if candidate.contains("\\") || candidate.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                throw FDBAppError.problem(
                    ProblemDetail(
                        code: "validation_failed",
                        status: 422,
                        title: "Invalid extension route path",
                        detail: "Extension route path contains illegal characters"
                    )
                )
            }
            for seg in candidate.split(separator: "/", omittingEmptySubsequences: false) {
                if seg == "." || seg == ".." {
                    throw FDBAppError.problem(
                        ProblemDetail(
                            code: "validation_failed",
                            status: 422,
                            title: "Invalid extension route path",
                            detail: "Extension route path must not contain dot segments"
                        )
                    )
                }
            }
        }

        let subSegments = try trimmedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { rawSeg -> String in
                guard let decoded = FDBDeepLinkParser.safePercentDecode(String(rawSeg)),
                      !decoded.isEmpty,
                      decoded != ".",
                      decoded != "..",
                      !decoded.contains("/"),
                      !decoded.contains("\\") else {
                    throw FDBAppError.problem(
                        ProblemDetail(
                            code: "validation_failed",
                            status: 422,
                            title: "Invalid extension route segment",
                            detail: "Extension route contains an unsafe path segment"
                        )
                    )
                }
                return decoded
            }

        return ["api", "v1", "ext", "routes", trimmedSlug] + subSegments
    }

    /// Invokes a control-plane authenticated extension proxy route (`/api/v1/ext/routes/<slug>/*`),
    /// forwarding hardware-stored Bearer or Session Cookie auth, `Origin`, `User-Agent`, and optional
    /// `Idempotency-Key` headers while blocking caller spoofing of auth or `X-Fdbase-*` identity headers.
    public func invokeExtensionRoute(
        endpoint: ServerEndpoint,
        slug: String,
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        idempotencyKey: String? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> Data {
        let normalizedMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"]
        guard allowedMethods.contains(normalizedMethod) else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Unsupported HTTP method",
                    detail: "Unsupported extension route method"
                )
            )
        }

        let pathSegments = try Self.resolveExtensionRouteSegments(slug: slug, path: path)
        var sanitizedHeaders: [String: String] = [:]
        for (key, value) in extraHeaders {
            let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.isEmpty || lower == "authorization" || lower == "cookie" || lower.hasPrefix("x-fdbase-") {
                continue
            }
            sanitizedHeaders[key] = value
        }
        if let trimmedKey = Self.nonBlank(idempotencyKey) {
            sanitizedHeaders["Idempotency-Key"] = trimmedKey
        }

        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: normalizedMethod,
            queryItems: queryItems,
            bodyData: bodyData,
            extraHeaders: sanitizedHeaders
        ) { data, _ in
            data
        }
    }

    private static func isValidExtensionSlug(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= 64 else { return false }
        let scalars = Array(slug.unicodeScalars)
        guard let first = scalars.first, first.value >= 0x61 && first.value <= 0x7A else {
            return false
        }
        for scalar in scalars.dropFirst() {
            let v = scalar.value
            let isLower = v >= 0x61 && v <= 0x7A
            let isDigit = v >= 0x30 && v <= 0x39
            let isHyphen = v == 0x2D
            if !isLower && !isDigit && !isHyphen {
                return false
            }
        }
        return true
    }

    // MARK: - Shell Bootstrap Parallel Fallback

    private func fallbackShellBootstrap(endpoint: ServerEndpoint) async throws -> CachedResponse<ShellBootstrap> {
        async let brandTask: BrandConfig? = try? fetchBrand(endpoint: endpoint)
        async let meTask: ShellAuthMe = fetchAuthMe(endpoint: endpoint)
        async let spacesTask: [SpaceSummary]? = try? listSpaces(endpoint: endpoint)
        async let approvalsCountTask: ApprovalCountSummary? = try? fetchApprovalCount(
            endpoint: endpoint,
            status: "pending",
            spaceSlug: nil
        )
        async let manifestTask: UIManifest? = try? fetchUIManifest(endpoint: endpoint)

        let me = try await meTask
        let brand = await brandTask ?? BrandConfig()
        let spaces = await spacesTask ?? []
        let approvalsCount = await approvalsCountTask
        let pendingCount = approvalsCount.map { $0.pending > 0 ? $0.pending : $0.count } ?? 0
        let uiManifest = await manifestTask ?? UIManifest()

        return CachedResponse(
            value: ShellBootstrap(
                brand: brand,
                me: me,
                spaces: spaces,
                pendingApprovalsCount: pendingCount,
                uiManifest: uiManifest
            ),
            etag: nil,
            notModified: false
        )
    }

    // MARK: - Core Execution Engine

    private enum ConditionalOutcome<T: Sendable & Equatable & Hashable> {
        case success(CachedResponse<T>)
        case httpFailure(Int, FDBAppError)
    }

    private func executeConditional<T: Decodable & Sendable & Equatable & Hashable>(
        endpoint: ServerEndpoint?,
        baseURL: String,
        pathSegments: [String],
        ifNoneMatch: String?,
        type: T.Type
    ) async throws -> ConditionalOutcome<T> {
        let url = try buildURL(baseURL: baseURL, pathSegments: pathSegments, queryItems: [])
        var extraHeaders: [String: String] = [:]
        if let etag = ifNoneMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty {
            extraHeaders["If-None-Match"] = etag
        }

        var attempt = 0
        while true {
            let generation: UInt64
            if let endpoint {
                generation = await unauthorizedCoordinator.currentGeneration(for: endpoint.serverID)
            } else {
                generation = 0
            }

            let request = try await buildRequest(
                url: url,
                method: "GET",
                bodyData: nil,
                endpoint: endpoint,
                includeOriginHeader: endpoint != nil,
                extraHeaders: extraHeaders,
                preferSessionCookie: false
            )

            let (data, httpResponse) = try await performDataRequest(request, host: url.host)
            let status = httpResponse.statusCode
            let responseETag = httpResponse.value(forHTTPHeaderField: "ETag")

            if status == 304 {
                return .success(
                    CachedResponse(
                        value: nil,
                        etag: responseETag ?? ifNoneMatch,
                        notModified: true
                    )
                )
            }

            if status == 401, let endpoint, attempt == 0 {
                let recovered = await unauthorizedCoordinator.handleUnauthorized(
                    serverID: endpoint.serverID,
                    seenGeneration: generation
                )
                if recovered {
                    attempt += 1
                    continue
                }
            }

            if (200...299).contains(status) {
                do {
                    let parsed = try Self.makeDecoder().decode(type, from: data)
                    return .success(CachedResponse(value: parsed, etag: responseETag, notModified: false))
                } catch {
                    throw FDBNetworkErrorMapper.mapTransportError(error, host: url.host, pinningDelegate: pinningDelegate)
                }
            }

            let mapped = FDBNetworkErrorMapper.mapHTTPFailure(
                status: status,
                contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
                bodyData: data
            )
            return .httpFailure(status, mapped)
        }
    }

    private func executeUnauthenticated<T: Sendable>(
        baseURL: String,
        pathSegments: [String],
        method: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        includeOriginHeader: Bool = false,
        extraHeaders: [String: String] = [:],
        parser: (Data, HTTPURLResponse) throws -> T
    ) async throws -> T {
        let url = try buildURL(baseURL: baseURL, pathSegments: pathSegments, queryItems: queryItems)
        let request = try await buildRequest(
            url: url,
            method: method,
            bodyData: bodyData,
            endpoint: nil,
            includeOriginHeader: includeOriginHeader,
            extraHeaders: extraHeaders,
            preferSessionCookie: false
        )
        let (data, httpResponse) = try await performDataRequest(request, host: url.host)
        let status = httpResponse.statusCode
        guard (200...299).contains(status) else {
            throw FDBNetworkErrorMapper.mapHTTPFailure(
                status: status,
                contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
                bodyData: data
            )
        }
        do {
            return try parser(data, httpResponse)
        } catch {
            throw FDBNetworkErrorMapper.mapTransportError(error, host: url.host, pinningDelegate: pinningDelegate)
        }
    }

    private func executeAuthenticated<T: Sendable>(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        method: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        extraHeaders: [String: String] = [:],
        preferSessionCookie: Bool = false,
        parser: (Data, HTTPURLResponse) throws -> T
    ) async throws -> T {
        let url = try buildURL(baseURL: endpoint.baseURL, pathSegments: pathSegments, queryItems: queryItems)
        var attempt = 0

        while true {
            let generation = await unauthorizedCoordinator.currentGeneration(for: endpoint.serverID)
            let request = try await buildRequest(
                url: url,
                method: method,
                bodyData: bodyData,
                endpoint: endpoint,
                includeOriginHeader: true,
                extraHeaders: extraHeaders,
                preferSessionCookie: preferSessionCookie
            )

            let (data, httpResponse) = try await performDataRequest(request, host: url.host)
            let status = httpResponse.statusCode

            if status == 401, attempt == 0 {
                let recovered = await unauthorizedCoordinator.handleUnauthorized(
                    serverID: endpoint.serverID,
                    seenGeneration: generation
                )
                if recovered {
                    attempt += 1
                    continue
                }
            }

            guard (200...299).contains(status) else {
                throw FDBNetworkErrorMapper.mapHTTPFailure(
                    status: status,
                    contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
                    bodyData: data
                )
            }

            do {
                return try parser(data, httpResponse)
            } catch {
                throw FDBNetworkErrorMapper.mapTransportError(error, host: url.host, pinningDelegate: pinningDelegate)
            }
        }
    }

    private func performDataRequest(
        _ request: URLRequest,
        host: String?
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw FDBAppError.unexpected(typeName: "NonHTTPURLResponse", detail: nil)
            }
            return (data, httpResponse)
        } catch {
            throw FDBNetworkErrorMapper.mapTransportError(
                error,
                host: host,
                pinningDelegate: pinningDelegate
            )
        }
    }

    private func buildRequest(
        url: URL,
        method: String,
        bodyData: Data?,
        endpoint: ServerEndpoint?,
        includeOriginHeader: Bool,
        extraHeaders: [String: String],
        preferSessionCookie: Bool
    ) async throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, application/problem+json", forHTTPHeaderField: "Accept")

        if includeOriginHeader, let origin = Self.extractOrigin(from: url) {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        }

        if let endpoint {
            let creds = try? await credentialVault.readCredentials(for: endpoint.serverID)
            let bearer = Self.nonBlank(creds?.bearerToken)
            let cookie = Self.nonBlank(creds?.sessionCookie)

            if preferSessionCookie, let cookie {
                request.setValue(Self.formatSessionCookieHeader(cookie), forHTTPHeaderField: "Cookie")
            } else if let bearer {
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            } else if let cookie {
                request.setValue(Self.formatSessionCookieHeader(cookie), forHTTPHeaderField: "Cookie")
            }
        }

        for (header, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }

        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }

        return request
    }

    private func buildURL(
        baseURL: String,
        pathSegments: [String],
        queryItems: [URLQueryItem]
    ) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            throw FDBAppError.unexpected(typeName: "InvalidBaseURL", detail: "Malformed base URL")
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        let encodedSegments = pathSegments.map { segment -> String in
            segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? segment
        }
        components.percentEncodedPath = basePath + "/" + encodedSegments.joined(separator: "/")
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw FDBAppError.unexpected(typeName: "InvalidRequestURL", detail: "Unable to construct URL")
        }
        return url
    }

    // MARK: - Helpers

    private static func extractOrigin(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = url.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            return isDefault ? "\(scheme)://\(formattedHost)" : "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func formatSessionCookieHeader(_ raw: String) -> String {
        raw.contains("=") ? raw : "\(sessionCookieName)=\(raw)"
    }

    static func extractSessionCookie(from response: HTTPURLResponse) -> String? {
        // 1. Prefer Foundation's RFC 6265 cookie parser (correctly handles commas in Expires dates)
        if let url = response.url {
            var stringHeaders: [String: String] = [:]
            for (k, v) in response.allHeaderFields {
                if let ks = k as? String, let vs = v as? String {
                    stringHeaders[ks] = vs
                }
            }
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
            if let match = cookies.first(where: { $0.name.lowercased() == sessionCookieName }),
               !match.value.isEmpty {
                return match.value
            }
        }

        // 2. Fallback regex scan on Set-Cookie header in case URL was nil or header non-standard
        if let rawSetCookie = response.value(forHTTPHeaderField: "Set-Cookie") {
            let pattern = #"(?i)\bfdbase_session=([^;\s,]+)"#
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: rawSetCookie, range: NSRange(rawSetCookie.startIndex..<rawSetCookie.endIndex, in: rawSetCookie)),
               let valueRange = Range(match.range(at: 1), in: rawSetCookie) {
                let val = String(rawSetCookie[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty {
                    return val
                }
            }
        }
        return nil
    }

    private static func decodeListEnvelope<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        envelopeKeys: [String]
    ) throws -> [T] {
        guard !data.isEmpty else { return [] }
        let decoder = makeDecoder()
        if let direct = try? decoder.decode([T].self, from: data) {
            return direct
        }
        let wrapper = try decoder.decode(DynamicListEnvelope<T>.self, from: data)
        for key in envelopeKeys {
            if let list = wrapper.lists[key] {
                return list
            }
        }
        return []
    }

    private func executeHubChatCollection<T: Sendable>(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        method: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        parser: (Data, HTTPURLResponse) throws -> T
    ) async throws -> T {
        do {
            return try await executeAuthenticated(
                endpoint: endpoint,
                pathSegments: pathSegments,
                method: method,
                queryItems: queryItems,
                bodyData: bodyData,
                parser: parser
            )
        } catch let appError as FDBAppError {
            if Self.isCollectionPluginUnavailable(appError) {
                throw FDBAppError.pluginUnavailable(
                    slug: FDBExtensionSlugs.workspaceHubChat,
                    detail: "route_unavailable"
                )
            }
            throw appError
        }
    }

    private func executeHubChatItem<T: Sendable>(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        method: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        parser: (Data, HTTPURLResponse) throws -> T
    ) async throws -> T {
        do {
            return try await executeAuthenticated(
                endpoint: endpoint,
                pathSegments: pathSegments,
                method: method,
                queryItems: queryItems,
                bodyData: bodyData,
                parser: parser
            )
        } catch let appError as FDBAppError {
            if Self.isUnmountedExtensionRoute(appError) {
                throw FDBAppError.pluginUnavailable(
                    slug: FDBExtensionSlugs.workspaceHubChat,
                    detail: "route_unavailable"
                )
            }
            throw appError
        }
    }

    private static func isCollectionPluginUnavailable(_ error: FDBAppError) -> Bool {
        switch error {
        case let .httpStatus(status, _):
            return status == 404 || status == 501
        case let .problem(problem):
            return problem.status == 404 || problem.status == 501
        default:
            return false
        }
    }

    private static func isUnmountedExtensionRoute(_ error: FDBAppError) -> Bool {
        switch error {
        case let .httpStatus(status, rawBody):
            if status == 501 {
                return true
            }
            if status == 404 {
                let trimmed = rawBody?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return !trimmed.hasPrefix("{")
            }
            return false
        case let .problem(problem):
            return problem.status == 501
        default:
            return false
        }
    }

    private static func parseBooleanFlag(from data: Data, key: String, defaultValue: Bool) -> Bool {
        parseAnyBooleanFlag(from: data, keys: [key], defaultValue: defaultValue)
    }

    private static func parseAnyBooleanFlag(from data: Data, keys: [String], defaultValue: Bool) -> Bool {
        guard !data.isEmpty,
              let json = try? makeDecoder().decode([String: AnyJSONValue].self, from: data) else {
            return defaultValue
        }
        for key in keys {
            if let flag = json[key]?.boolValue {
                return flag
            }
        }
        return defaultValue
    }

    private static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private struct MarkReadBody: Encodable {
    let lastReadSeq: Int64

    enum CodingKeys: String, CodingKey {
        case lastReadSeq = "last_read_seq"
    }
}

private struct StopConversationBody: Encodable {
    let reason: String
}

private struct CancelAgentRunBody: Encodable {
    let reason: String?
}

private struct DynamicListEnvelope<T: Decodable>: Decodable {
    let lists: [String: [T]]

    private struct DynamicKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        var parsed: [String: [T]] = [:]
        for key in container.allKeys {
            if let array = try? container.decode([T].self, forKey: key) {
                parsed[key.stringValue] = array
            }
        }
        self.lists = parsed
    }
}
