import FDBCore
import FDBSecurity
import Foundation
import os

/// Wire response returned by `POST /api/v1/auth/api-tokens/{id}/rotate`.
public struct RotatedAPITokenResponse: Sendable, Codable, Equatable, Hashable, CustomStringConvertible {
    public let token: String
    public let tokenID: String?
    public let expiresAt: String?
    public let scopes: [String]

    public init(
        token: String,
        tokenID: String? = nil,
        expiresAt: String? = nil,
        scopes: [String] = []
    ) {
        self.token = token
        self.tokenID = tokenID
        self.expiresAt = expiresAt
        self.scopes = scopes
    }

    enum CodingKeys: String, CodingKey {
        case token
        case apiToken = "api_token"
        case desktopToken = "desktop_token"
        case id
        case tokenID = "token_id"
        case desktopTokenID = "desktop_token_id"
        case expiresAt = "expires_at"
        case desktopTokenExpiresAt = "desktop_token_expires_at"
        case scopes
        case desktopTokenScopes = "desktop_token_scopes"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resolvedToken = try container.decodeIfPresent(String.self, forKey: .token)
            ?? container.decodeIfPresent(String.self, forKey: .apiToken)
            ?? container.decodeIfPresent(String.self, forKey: .desktopToken)
            ?? ""
        token = resolvedToken
        tokenID = try container.decodeIfPresent(String.self, forKey: .tokenID)
            ?? container.decodeIfPresent(String.self, forKey: .desktopTokenID)
            ?? container.decodeIfPresent(String.self, forKey: .id)
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
            ?? container.decodeIfPresent(String.self, forKey: .desktopTokenExpiresAt)
        scopes = try container.decodeIfPresent([String].self, forKey: .scopes)
            ?? container.decodeIfPresent([String].self, forKey: .desktopTokenScopes)
            ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(token, forKey: .token)
        try container.encodeIfPresent(tokenID, forKey: .tokenID)
        try container.encodeIfPresent(expiresAt, forKey: .expiresAt)
        try container.encode(scopes, forKey: .scopes)
    }

    public var description: String {
        "RotatedAPITokenResponse(token=[REDACTED], tokenID=\(tokenID ?? "nil"), expiresAt=\(expiresAt ?? "nil"))"
    }
}

/// Thread-safe reusable pool of `JSONEncoder` and `JSONDecoder` instances eliminating
/// per-request heap allocations while avoiding concurrent mutation of Foundation codecs.
private final class JSONCodecPool: Sendable {
    // safety-audit: Encoders/decoders are exclusively checked out & returned under OSAllocatedUnfairLock; never shared concurrently across threads.
    private struct Storage: @unchecked Sendable {
        var decoders: [JSONDecoder] = []
        var encoders: [JSONEncoder] = []
    }

    private static let maxPooled = 8
    private let storage = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder: JSONDecoder = storage.withLock { s in
            s.decoders.popLast() ?? JSONDecoder()
        }
        defer {
            storage.withLock { s in
                if s.decoders.count < Self.maxPooled {
                    s.decoders.append(decoder)
                }
            }
        }
        return try decoder.decode(type, from: data)
    }

    func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder: JSONEncoder = storage.withLock { s in
            if let reused = s.encoders.popLast() {
                return reused
            }
            let created = JSONEncoder()
            created.outputFormatting = [.sortedKeys]
            return created
        }
        defer {
            storage.withLock { s in
                if s.encoders.count < Self.maxPooled {
                    s.encoders.append(encoder)
                }
            }
        }
        return try encoder.encode(value)
    }
}

/// Zero-dependency native `URLSession` implementation of ``FDBAPIClientProtocol``
/// with full live `fdbased` wire-parity:
/// - Explicit `User-Agent: FDBase-iOS/<clientVersion> (iPhone; iOS; Mobile; Apple)` on every request.
/// - Session cookie preference on `/api/v1/auth/sessions*`, `/api/v1/auth/api-tokens/*/rotate`, and `/api/v1/auth/logout`.
/// - `Set-Cookie: fdbase_session=...` capture on login, pair-code redeem, and desktop exchange.
/// - Header-only `Idempotency-Key` on `POST /api/v1/approvals/{id}/decide`.
/// - `ETag` / `If-None-Match` (`304 Not Modified`) caching on `/capabilities` & `/shell/bootstrap`.
/// - Automatic `404`/`405` parallel fallback for `/api/v1/shell/bootstrap`.
/// - `429 Retry-After` + idempotent `GET` transient retry with jittered backoff.
/// - Single-flight 401 gate & API token rotation via ``UnauthorizedCoordinator``.
public final class URLSessionFDBAPIClient: FDBAPIClientProtocol, Sendable {
    public typealias SleepClosure = @Sendable (UInt64) async throws -> Void

    public static let defaultClientVersion = FDBVersion.current
    public static let defaultUserAgent = FDBClientUserAgent.defaultIOS
    public static let sessionCookieName = "fdbase_session"

    private static let codecPool = JSONCodecPool()
    private static let setCookieFallbackRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)\bfdbase_session=([^;\s,]+)"#
    )

    private let session: URLSession
    private let ownsSession: Bool
    private let credentialVault: any CredentialVaultProtocol
    private let pinningDelegate: SPKIPinningDelegate?
    private let unauthorizedCoordinator: UnauthorizedCoordinator
    private let maxIdempotentRetries: Int
    private let retrySleep: SleepClosure
    private let userAgent: String
    private let logger: any SafeLoggerProtocol

    public static func makeUserAgent(clientVersion: String) -> String {
        let cleaned = clientVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = cleaned.isEmpty ? defaultClientVersion : cleaned
        return FDBClientUserAgent.iOS(version: version)
    }

    public init(
        session: URLSession? = nil,
        credentialVault: any CredentialVaultProtocol,
        pinningDelegate: SPKIPinningDelegate? = nil,
        unauthorizedCoordinator: UnauthorizedCoordinator = UnauthorizedCoordinator(),
        userAgent: String = URLSessionFDBAPIClient.defaultUserAgent,
        clientVersion: String? = nil,
        maxIdempotentRetries: Int = 2,
        retrySleep: @escaping SleepClosure = { try await Task.sleep(nanoseconds: $0) },
        logger: any SafeLoggerProtocol = SafeLogger()
    ) {
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            #if os(iOS)
            config.multipathServiceType = .handover
            #endif
            self.session = URLSession(configuration: config, delegate: pinningDelegate, delegateQueue: nil)
            self.ownsSession = true
        }
        self.credentialVault = credentialVault
        self.pinningDelegate = pinningDelegate
        self.unauthorizedCoordinator = unauthorizedCoordinator
        self.maxIdempotentRetries = max(0, min(maxIdempotentRetries, 5))
        self.retrySleep = retrySleep
        if let clientVersion, userAgent == URLSessionFDBAPIClient.defaultUserAgent {
            self.userAgent = Self.makeUserAgent(clientVersion: clientVersion)
        } else {
            self.userAgent = userAgent
        }
        self.logger = logger
    }

    /// Explicitly releases owned `URLSession` connections when tearing down a client instance.
    public func invalidate() {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    // MARK: - Discovery & Shell

    public func fetchHealth(baseURL: String) async throws -> ServerHealthResponse {
        try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "health"],
            method: "GET"
        ) { data, _ in
            try Self.codecPool.decode(ServerHealthResponse.self, from: data)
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

    /// Evaluates version skew AND `api_version` compatibility against `ServerCapabilities`,
    /// throwing `FDBAppError.versionHardBlocked` when incompatible.
    public func evaluateVersionSkew(
        clientVersion: String,
        capabilities: ServerCapabilities
    ) throws -> VersionSkewState {
        let apiVer = capabilities.apiVersion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !apiVer.isEmpty && apiVer != "v1" {
            let required = Self.nonBlank(capabilities.minMobileVersion)
                ?? Self.nonBlank(capabilities.hardBlockBelow)
                ?? capabilities.serverVersion
            throw FDBAppError.versionHardBlocked(clientVersion: clientVersion, requiredVersion: required)
        }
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
            try Self.codecPool.decode(BrandConfig.self, from: data)
        }
    }

    // MARK: - Authentication, Token Rotation & Sessions

    public func login(endpoint: ServerEndpoint, request: LoginRequest) async throws -> LoginResponse {
        let bodyData = try Self.codecPool.encode(request)
        return try await executeUnauthenticated(
            baseURL: endpoint.baseURL,
            pathSegments: ["api", "v1", "auth", "login"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, response in
            let parsed = try Self.codecPool.decode(LoginResponse.self, from: data)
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
            try Self.codecPool.decode(ShellAuthMe.self, from: data)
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
        let safeSessionID = try Self.validateSinglePathSegment(sessionID, fieldName: "session_id")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "sessions", safeSessionID],
            method: "DELETE",
            preferSessionCookie: true
        ) { data, _ in
            Self.parseBooleanFlag(from: data, key: "deleted", defaultValue: true)
        }
    }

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

    /// Rotates a scoped API / desktop Bearer token via `POST /api/v1/auth/api-tokens/{id}/rotate`
    /// (falling back to `/api/v1/auth/tokens/{id}/rotate` on older server builds), preferring
    /// session-cookie authentication so expired Bearer tokens can be rotated seamlessly.
    public func rotateAPIToken(
        endpoint: ServerEndpoint,
        tokenID: String
    ) async throws -> RotatedAPITokenResponse {
        let safeTokenID = try Self.validateSinglePathSegment(tokenID, fieldName: "token_id")
        do {
            return try await executeTokenRotationRequest(
                endpoint: endpoint,
                pathSegments: ["api", "v1", "auth", "api-tokens", safeTokenID, "rotate"]
            )
        } catch let appError as FDBAppError {
            if case let .httpStatus(status, rawBody) = appError, status == 404 {
                let trimmed = rawBody?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmed.hasPrefix("{") {
                    return try await executeTokenRotationRequest(
                        endpoint: endpoint,
                        pathSegments: ["api", "v1", "auth", "tokens", safeTokenID, "rotate"]
                    )
                }
            }
            throw appError
        }
    }

    /// Attempts single-flight credential recovery for `endpoint` using stored `refreshHint` (token ID)
    /// and `sessionCookie`, updating `credentialVault` in-place when rotation succeeds.
    public func refreshCredentials(for endpoint: ServerEndpoint) async -> Bool {
        guard let existing = try? await credentialVault.readCredentials(for: endpoint.serverID) else {
            return false
        }
        guard let tokenID = Self.nonBlank(existing.refreshHint) else {
            return false
        }
        do {
            let rotated = try await rotateAPIToken(endpoint: endpoint, tokenID: tokenID)
            guard let newToken = Self.nonBlank(rotated.token) else {
                return false
            }
            let updated = ServerCredentials(
                bearerToken: newToken,
                sessionCookie: existing.sessionCookie,
                refreshHint: Self.nonBlank(rotated.tokenID) ?? tokenID,
                sessionID: existing.sessionID,
                tokenExpiresAt: Self.nonBlank(rotated.expiresAt) ?? existing.tokenExpiresAt,
                spkiPins: existing.spkiPins
            )
            try await credentialVault.saveCredentials(updated, for: endpoint.serverID)
            return true
        } catch {
            logger.log(.warning, category: "FDBNetworking", message: "Token rotation failed for server \(endpoint.serverID)")
            return false
        }
    }

    /// Convenience helper wiring `unauthorizedCoordinator` to automatically rotate API tokens for known endpoints.
    public func attachTokenRotationHandler(
        endpointResolver: @escaping @Sendable (String) async -> ServerEndpoint?
    ) async {
        await unauthorizedCoordinator.setHandler { [weak self] serverID in
            guard let self, let endpoint = await endpointResolver(serverID) else {
                return false
            }
            return await self.refreshCredentials(for: endpoint)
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
        let bodyData = try Self.codecPool.encode(PairCodePreviewRequest(code: code))
        return try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "pair-codes", "preview"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, _ in
            try Self.codecPool.decode(PairCodePreview.self, from: data)
        }
    }

    public func redeemPairCode(
        baseURL: String,
        request: PairCodeRedeemRequest
    ) async throws -> PairCodeRedeemResponse {
        let bodyData = try Self.codecPool.encode(request)
        return try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "pair-codes", "redeem"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, response in
            let result = try Self.codecPool.decode(PairCodeRedeemResult.self, from: data)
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
        let bodyData = try Self.codecPool.encode(request)
        return try await executeUnauthenticated(
            baseURL: baseURL,
            pathSegments: ["api", "v1", "auth", "desktop", "exchange"],
            method: "POST",
            bodyData: bodyData,
            includeOriginHeader: true
        ) { data, response in
            let parsed = try Self.codecPool.decode(LoginResponse.self, from: data)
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
        let safeSpaceSlug = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        var query: [URLQueryItem] = []
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query.append(URLQueryItem(name: "path", value: path))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "spaces", safeSpaceSlug, "tree"],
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
        let safeSpaceSlug = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "spaces", safeSpaceSlug, "file"],
            method: "GET",
            queryItems: [URLQueryItem(name: "path", value: path)]
        ) { data, response in
            let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            let rawText = String(data: data, encoding: .utf8) ?? ""
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if contentType.contains("json") || trimmed.hasPrefix("{") {
                let decoded = try Self.codecPool.decode(FileContent.self, from: data)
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

    public func fetchFileGovernance(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String
    ) async throws -> KBFileGovernance? {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        do {
            return try await executeAuthenticated(
                endpoint: endpoint,
                pathSegments: ["api", "v1", "spaces", safeSpace, "files", "governance"],
                method: "GET",
                queryItems: [URLQueryItem(name: "path", value: path)]
            ) { data, _ in
                guard !data.isEmpty else { return nil }
                return try Self.codecPool.decode(KBFileGovernance.self, from: data)
            }
        } catch let appError as FDBAppError {
            if case let .httpStatus(status, _) = appError, status == 404 {
                return nil
            }
            if case let .problem(problem) = appError, problem.status == 404 {
                return nil
            }
            throw appError
        }
    }

    // MARK: - Multi-Dimensional Tables (/api/v1/tables/*)

    public func listTables(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [TableSummary] {
        var items: [URLQueryItem] = []
        if let spaceSlug = Self.nonBlank(spaceSlug) {
            items.append(URLQueryItem(name: "space", value: spaceSlug))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let offset {
            items.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "tables"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(TableSummary.self, from: data, envelopeKeys: ["items", "tables"])
        }
    }

    public func fetchTableSchema(
        endpoint: ServerEndpoint,
        tableID: String
    ) async throws -> TableWithSchema {
        let safeID = try Self.validateSinglePathSegment(tableID, fieldName: "table_id")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "tables", safeID],
            method: "GET"
        ) { data, _ in
            try Self.codecPool.decode(TableWithSchema.self, from: data)
        }
    }

    public func queryTableRecords(
        endpoint: ServerEndpoint,
        tableID: String,
        request: TableQueryRequest
    ) async throws -> TableQueryResult {
        let safeID = try Self.validateSinglePathSegment(tableID, fieldName: "table_id")
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "tables", safeID, "records", "query"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(TableQueryResult.self, from: data)
        }
    }

    public func createTableRecord(
        endpoint: ServerEndpoint,
        tableID: String,
        request: CreateTableRecordRequest
    ) async throws -> TableRecord {
        let safeID = try Self.validateSinglePathSegment(tableID, fieldName: "table_id")
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "tables", safeID, "records"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(TableRecord.self, from: data)
        }
    }

    public func updateTableRecord(
        endpoint: ServerEndpoint,
        tableID: String,
        recordID: String,
        request: UpdateTableRecordRequest
    ) async throws -> TableRecord {
        let safeTableID = try Self.validateSinglePathSegment(tableID, fieldName: "table_id")
        let safeRecordID = try Self.validateSinglePathSegment(recordID, fieldName: "record_id")
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "tables", safeTableID, "records", safeRecordID],
            method: "PATCH",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(TableRecord.self, from: data)
        }
    }

    // MARK: - Workspace Calendar (/api/v1/ext/routes/workspace-calendar/*)

    public func listCalendars(
        endpoint: ServerEndpoint,
        spaceSlug: String?
    ) async throws -> [WorkspaceCalendarSummary] {
        var items: [URLQueryItem] = []
        if let spaceSlug = Self.nonBlank(spaceSlug) {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceCalendar,
            path: "calendars"
        )
        return try await executeExtensionCollection(
            slug: FDBExtensionSlugs.workspaceCalendar,
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(
                WorkspaceCalendarSummary.self,
                from: data,
                envelopeKeys: ["calendars", "items"]
            )
        }
    }

    public func listCalendarEvents(
        endpoint: ServerEndpoint,
        start: String?,
        end: String?,
        timezone: String?,
        calendarID: String?,
        spaceSlug: String?,
        query: String?,
        limit: Int?
    ) async throws -> [CalendarEventItem] {
        var items: [URLQueryItem] = []
        if let start = Self.nonBlank(start) {
            items.append(URLQueryItem(name: "start", value: start))
        }
        if let end = Self.nonBlank(end) {
            items.append(URLQueryItem(name: "end", value: end))
        }
        if let timezone = Self.nonBlank(timezone) {
            items.append(URLQueryItem(name: "timezone", value: timezone))
        }
        if let calendarID = Self.nonBlank(calendarID) {
            items.append(URLQueryItem(name: "calendar_id", value: calendarID))
        }
        if let spaceSlug = Self.nonBlank(spaceSlug) {
            items.append(URLQueryItem(name: "space_slug", value: spaceSlug))
        }
        if let query = Self.nonBlank(query) {
            items.append(URLQueryItem(name: "q", value: query))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceCalendar,
            path: "events"
        )
        return try await executeExtensionCollection(
            slug: FDBExtensionSlugs.workspaceCalendar,
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(
                CalendarEventItem.self,
                from: data,
                envelopeKeys: ["events", "items"]
            )
        }
    }

    public func createCalendarEvent(
        endpoint: ServerEndpoint,
        request: CreateCalendarEventRequest
    ) async throws -> CalendarEventItem {
        let bodyData = try Self.codecPool.encode(request)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceCalendar,
            path: "events"
        )
        return try await executeExtensionCollection(
            slug: FDBExtensionSlugs.workspaceCalendar,
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(CalendarEventItem.self, from: data)
        }
    }

    public func fetchCalendarFreeBusy(
        endpoint: ServerEndpoint,
        request: CalendarFreeBusyRequest
    ) async throws -> CalendarFreeBusyResult {
        let bodyData = try Self.codecPool.encode(request)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceCalendar,
            path: "freebusy"
        )
        return try await executeExtensionCollection(
            slug: FDBExtensionSlugs.workspaceCalendar,
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(CalendarFreeBusyResult.self, from: data)
        }
    }

    public func findCalendarSlots(
        endpoint: ServerEndpoint,
        request: CalendarFindSlotsRequest
    ) async throws -> CalendarFindSlotsResult {
        let bodyData = try Self.codecPool.encode(request)
        let pathSegments = try Self.resolveExtensionRouteSegments(
            slug: FDBExtensionSlugs.workspaceCalendar,
            path: "find-slots"
        )
        return try await executeExtensionCollection(
            slug: FDBExtensionSlugs.workspaceCalendar,
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(CalendarFindSlotsResult.self, from: data)
        }
    }

    // MARK: - Ontology (/api/v1/ontology/spaces/{slug}/*)

    public func listOntologySchemas(
        endpoint: ServerEndpoint,
        spaceSlug: String
    ) async throws -> [OntologySchemaRecord] {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "ontology", "spaces", safeSpace, "schemas"],
            method: "GET"
        ) { data, _ in
            try Self.decodeListEnvelope(OntologySchemaRecord.self, from: data, envelopeKeys: ["items", "schemas"])
        }
    }

    public func queryOntologyObjects(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        objectType: String,
        request: OntologyQueryObjectsRequest
    ) async throws -> OntologyQueryObjectsResult {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        let safeNamespace = try Self.validateSinglePathSegment(namespace, fieldName: "namespace")
        let safeObjectType = try Self.validateSinglePathSegment(objectType, fieldName: "object_type")
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: [
                "api", "v1", "ontology", "spaces", safeSpace,
                "namespaces", safeNamespace, "objects", safeObjectType, "query",
            ],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(OntologyQueryObjectsResult.self, from: data)
        }
    }

    public func fetchOntologyObject(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        objectType: String,
        objectID: String
    ) async throws -> OntologyObjectInstance {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        let safeNamespace = try Self.validateSinglePathSegment(namespace, fieldName: "namespace")
        let safeObjectType = try Self.validateSinglePathSegment(objectType, fieldName: "object_type")
        let safeObjectID = try Self.validateSinglePathSegment(objectID, fieldName: "object_id")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: [
                "api", "v1", "ontology", "spaces", safeSpace,
                "namespaces", safeNamespace, "objects", safeObjectType, safeObjectID,
            ],
            method: "GET"
        ) { data, _ in
            try Self.codecPool.decode(OntologyObjectInstance.self, from: data)
        }
    }

    public func traverseOntologyLinks(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        linkType: String,
        request: OntologyTraverseLinksRequest
    ) async throws -> OntologyTraverseLinksResult {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        let safeNamespace = try Self.validateSinglePathSegment(namespace, fieldName: "namespace")
        let safeLinkType = try Self.validateSinglePathSegment(linkType, fieldName: "link_type")
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: [
                "api", "v1", "ontology", "spaces", safeSpace,
                "namespaces", safeNamespace, "links", safeLinkType, "traverse",
            ],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(OntologyTraverseLinksResult.self, from: data)
        }
    }

    public func listOntologyActionExecutions(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String?,
        limit: Int?
    ) async throws -> [OntologyActionExecutionRecord] {
        let safeSpace = try Self.validateSinglePathSegment(spaceSlug, fieldName: "space_slug")
        var items: [URLQueryItem] = []
        if let namespace = Self.nonBlank(namespace) {
            items.append(URLQueryItem(name: "namespace", value: namespace))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "ontology", "spaces", safeSpace, "actions", "executions"],
            method: "GET",
            queryItems: items
        ) { data, _ in
            try Self.decodeListEnvelope(OntologyActionExecutionRecord.self, from: data, envelopeKeys: ["items"])
        }
    }

    public func batchQueryOntologyObjects(
        endpoint: ServerEndpoint,
        request: OntologyBatchQueryRequest
    ) async throws -> OntologyBatchQueryResult {
        guard !request.queries.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Empty batch query",
                    detail: "queries must not be empty"
                )
            )
        }
        guard request.queries.count <= OntologyBatchQueryRequest.maxBatchQueryItems else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Batch query limit exceeded",
                    detail: "queries exceeds maximum batch size of \(OntologyBatchQueryRequest.maxBatchQueryItems)"
                )
            )
        }
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "ontology", "batch-query"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(OntologyBatchQueryResult.self, from: data)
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
        let bodyData = try Self.codecPool.encode(request)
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
            try Self.codecPool.decode(ConversationSummary.self, from: data)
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
            try Self.codecPool.decode(ConversationUnreadSummary.self, from: data)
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
        let bodyData = try Self.codecPool.encode(request)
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
            let decoded = try Self.codecPool.decode(SendMessageResult.self, from: data)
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
        let bodyData = try Self.codecPool.encode(request)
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
            let decoded = try Self.codecPool.decode(TriggerAgentRunResult.self, from: data)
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
        let bodyData = try Self.codecPool.encode(StopConversationBody(reason: "user_canceled"))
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
        let bodyData = try Self.codecPool.encode(payload)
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
        let bodyData = try Self.codecPool.encode(request)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "agent", "runs"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(StartAgentRunResult.self, from: data)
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
            try Self.codecPool.decode(AgentRunDetail.self, from: data)
        }
    }

    public func cancelAgentRun(
        endpoint: ServerEndpoint,
        runID: String,
        reason: String?
    ) async throws -> CancelAgentRunResult {
        let safeRunID = try Self.validateSinglePathSegment(runID, fieldName: "run_id")
        let body = CancelAgentRunBody(reason: Self.nonBlank(reason))
        let bodyData = try Self.codecPool.encode(body)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "agent", "runs", safeRunID, "cancel"],
            method: "POST",
            bodyData: bodyData
        ) { data, _ in
            try Self.codecPool.decode(CancelAgentRunResult.self, from: data)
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
            try Self.codecPool.decode(ApprovalCountSummary.self, from: data)
        }
    }

    public func fetchApproval(endpoint: ServerEndpoint, approvalID: String) async throws -> ApprovalItem {
        let safeApprovalID = try Self.validateSinglePathSegment(approvalID, fieldName: "approval_id")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", safeApprovalID],
            method: "GET"
        ) { data, _ in
            try Self.codecPool.decode(ApprovalItem.self, from: data)
        }
    }

    public func fetchApprovalTimeline(
        endpoint: ServerEndpoint,
        approvalID: String
    ) async throws -> [ApprovalTimelineEntry] {
        let safeApprovalID = try Self.validateSinglePathSegment(approvalID, fieldName: "approval_id")
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", safeApprovalID, "timeline"],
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
                    approvalID: safeApprovalID,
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
        let safeApprovalID = try Self.validateSinglePathSegment(approvalID, fieldName: "approval_id")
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
        let bodyData = try Self.codecPool.encode(decision)
        return try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "approvals", safeApprovalID, "decide"],
            method: "POST",
            bodyData: bodyData,
            extraHeaders: ["Idempotency-Key": trimmedKey]
        ) { data, _ in
            if data.isEmpty {
                return DecideApprovalResponse()
            }
            let decoded = try Self.codecPool.decode(DecideApprovalResponse.self, from: data)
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
            try Self.codecPool.decode(DashboardOverview.self, from: data)
        }
    }

    public func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest {
        try await executeAuthenticated(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "extensions", "ui-manifest"],
            method: "GET"
        ) { data, _ in
            try Self.codecPool.decode(UIManifest.self, from: data)
        }
    }

    // MARK: - Dynamic Plugin Tone IR & Ontology Actions (PR #11 Preserved)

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
        let bodyData = try Self.codecPool.encode(request)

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
            let decoded = try Self.codecPool.decode(OntologyActionExecuteResponse.self, from: data)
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

    /// Strictly validates a single dynamic URL path segment (such as `conversation_id`, `approval_id`,
    /// `space_slug`, `session_id`, `token_id`, or `run_id`), blocking empty values, path separators,
    /// dot-segments (`..`), query/fragment delimiters, control characters, and raw or multi-encoded traversal payloads.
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

    // MARK: - Core Execution Engine (401 Single-Flight + 429 Retry-After + Idempotent GET Retry)

    private enum ConditionalOutcome<T: Sendable & Equatable & Hashable> {
        case success(CachedResponse<T>)
        case httpFailure(Int, FDBAppError)
    }

    private func executeTokenRotationRequest(
        endpoint: ServerEndpoint,
        pathSegments: [String]
    ) async throws -> RotatedAPITokenResponse {
        let url = try buildURL(baseURL: endpoint.baseURL, pathSegments: pathSegments, queryItems: [])
        let request = try await buildRequest(
            url: url,
            method: "POST",
            bodyData: Data("{}".utf8),
            endpoint: endpoint,
            includeOriginHeader: true,
            extraHeaders: [:],
            preferSessionCookie: true
        )
        let (data, httpResponse) = try await performDataRequestWithRetry(
            request,
            host: url.host,
            isRetrySafe: false
        )
        guard (200...299).contains(httpResponse.statusCode) else {
            throw FDBNetworkErrorMapper.mapHTTPFailure(
                status: httpResponse.statusCode,
                contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
                bodyData: data
            )
        }
        let parsed = try Self.codecPool.decode(RotatedAPITokenResponse.self, from: data)
        guard Self.nonBlank(parsed.token) != nil else {
            throw FDBAppError.decodingFailed(detail: "rotated_api_token_missing")
        }
        return parsed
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

        var authAttempt = 0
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

            let (data, httpResponse) = try await performDataRequestWithRetry(
                request,
                host: url.host,
                isRetrySafe: true
            )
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

            if status == 401, let endpoint, authAttempt == 0 {
                let recovered = await unauthorizedCoordinator.handleUnauthorized(
                    serverID: endpoint.serverID,
                    seenGeneration: generation
                )
                if recovered {
                    authAttempt += 1
                    continue
                }
            }

            if (200...299).contains(status) {
                do {
                    let parsed = try Self.codecPool.decode(type, from: data)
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
        let isRetrySafe = Self.isRequestRetrySafe(method: method, extraHeaders: extraHeaders)
        let (data, httpResponse) = try await performDataRequestWithRetry(
            request,
            host: url.host,
            isRetrySafe: isRetrySafe
        )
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
        let isRetrySafe = Self.isRequestRetrySafe(method: method, extraHeaders: extraHeaders)
        var authAttempt = 0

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

            let (data, httpResponse) = try await performDataRequestWithRetry(
                request,
                host: url.host,
                isRetrySafe: isRetrySafe
            )
            let status = httpResponse.statusCode

            if status == 401, authAttempt == 0 {
                let recovered = await unauthorizedCoordinator.handleUnauthorized(
                    serverID: endpoint.serverID,
                    seenGeneration: generation
                )
                if recovered {
                    authAttempt += 1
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

    private func performDataRequestWithRetry(
        _ request: URLRequest,
        host: String?,
        isRetrySafe: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        var retryIndex = 0
        while true {
            do {
                let (data, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw FDBAppError.unexpected(typeName: "NonHTTPURLResponse", detail: nil)
                }

                let status = httpResponse.statusCode
                if retryIndex < maxIdempotentRetries {
                    if status == 429 && (isRetrySafe || httpResponse.value(forHTTPHeaderField: "Retry-After") != nil) {
                        let waitNs = FDBNetworkErrorMapper.parseRetryAfterNanoseconds(
                            httpResponse.value(forHTTPHeaderField: "Retry-After")
                        ) ?? Self.transientBackoffNanoseconds(attempt: retryIndex)
                        retryIndex += 1
                        try await retrySleep(waitNs)
                        continue
                    }
                    if isRetrySafe && (status == 502 || status == 503 || status == 504) {
                        let waitNs = FDBNetworkErrorMapper.parseRetryAfterNanoseconds(
                            httpResponse.value(forHTTPHeaderField: "Retry-After")
                        ) ?? Self.transientBackoffNanoseconds(attempt: retryIndex)
                        retryIndex += 1
                        try await retrySleep(waitNs)
                        continue
                    }
                }
                return (data, httpResponse)
            } catch {
                let mapped = FDBNetworkErrorMapper.mapTransportError(
                    error,
                    host: host,
                    pinningDelegate: pinningDelegate
                )
                if isRetrySafe,
                   retryIndex < maxIdempotentRetries,
                   let urlError = error as? URLError,
                   Self.isTransientRetryableURLError(urlError, mapped: mapped) {
                    let waitNs = Self.transientBackoffNanoseconds(attempt: retryIndex)
                    retryIndex += 1
                    try await retrySleep(waitNs)
                    continue
                }
                throw mapped
            }
        }
    }

    private static func isRequestRetrySafe(method: String, extraHeaders: [String: String]) -> Bool {
        let upper = method.uppercased()
        if upper == "GET" || upper == "HEAD" {
            return true
        }
        return extraHeaders.keys.contains { $0.lowercased() == "idempotency-key" }
    }

    private static func isTransientRetryableURLError(_ urlError: URLError, mapped: FDBAppError) -> Bool {
        switch mapped {
        case .spkiPinMismatch, .tlsError, .cancelled:
            return false
        default:
            break
        }
        switch urlError.code {
        case .networkConnectionLost, .timedOut:
            return true
        default:
            return false
        }
    }

    private static func transientBackoffNanoseconds(attempt: Int) -> UInt64 {
        let baseMs = UInt64(150) << UInt64(min(max(attempt, 0), 4))
        let jitteredMs = UInt64(Double(baseMs) * Double.random(in: 0.6...1.0))
        return max(UInt64(25), jitteredMs) * 1_000_000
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
              let rawHost = url.host, !rawHost.isEmpty else {
            return nil
        }
        let bareHost = PairCodeURIValidator.canonicalHost(rawHost)
        guard !bareHost.isEmpty else { return nil }
        let formattedHost = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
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

        if let rawSetCookie = response.value(forHTTPHeaderField: "Set-Cookie"),
           let regex = setCookieFallbackRegex,
           let match = regex.firstMatch(in: rawSetCookie, range: NSRange(rawSetCookie.startIndex..<rawSetCookie.endIndex, in: rawSetCookie)),
           let valueRange = Range(match.range(at: 1), in: rawSetCookie) {
            let val = String(rawSetCookie[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty {
                return val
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
        if let direct = try? codecPool.decode([T].self, from: data) {
            return direct
        }
        let wrapper = try codecPool.decode(DynamicListEnvelope<T>.self, from: data)
        for key in envelopeKeys {
            if let list = wrapper.lists[key] {
                return list
            }
        }
        return []
    }

    private func executeExtensionCollection<T: Sendable>(
        slug: String,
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
                    slug: slug,
                    detail: "route_unavailable"
                )
            }
            throw appError
        }
    }

    private func executeHubChatCollection<T: Sendable>(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        method: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        parser: (Data, HTTPURLResponse) throws -> T
    ) async throws -> T {
        try await executeExtensionCollection(
            slug: FDBExtensionSlugs.workspaceHubChat,
            endpoint: endpoint,
            pathSegments: pathSegments,
            method: method,
            queryItems: queryItems,
            bodyData: bodyData,
            parser: parser
        )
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
              let json = try? codecPool.decode([String: AnyJSONValue].self, from: data) else {
            return defaultValue
        }
        for key in keys {
            if let flag = json[key]?.boolValue {
                return flag
            }
        }
        return defaultValue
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
