import Foundation

// MARK: - Narrow ISP REST Domain Client Protocols

/// Authentication, OIDC PKCE exchange, pair-code redemption, and active session governance (`FDBNetworking`).
public protocol AuthSessionClientProtocol: Sendable {
    func login(endpoint: ServerEndpoint, request: LoginRequest) async throws -> LoginResponse
    func fetchAuthMe(endpoint: ServerEndpoint) async throws -> ShellAuthMe
    func listAuthSessions(endpoint: ServerEndpoint) async throws -> [SessionInfo]
    func revokeAuthSession(endpoint: ServerEndpoint, sessionID: String) async throws -> Bool
    func logout(endpoint: ServerEndpoint) async throws -> Bool
    func previewPairCode(baseURL: String, code: String) async throws -> PairCodePreview
    func redeemPairCode(baseURL: String, request: PairCodeRedeemRequest) async throws -> PairCodeRedeemResponse
    func listOIDCProviders(baseURL: String) async throws -> [OIDCProvider]
    func exchangeDesktopOIDCCode(baseURL: String, request: DesktopExchangeRequest) async throws -> LoginResponse
}

/// Server discovery, version capabilities, shell bootstrap, brand overrides, dashboard overview, and UI manifest (`FDBNetworking`).
public protocol WorkspaceBootstrapClientProtocol: Sendable {
    func fetchHealth(baseURL: String) async throws -> ServerHealthResponse
    func fetchCapabilities(baseURL: String, ifNoneMatch: String?) async throws -> CachedResponse<ServerCapabilities>
    func fetchShellBootstrap(endpoint: ServerEndpoint, ifNoneMatch: String?) async throws -> CachedResponse<ShellBootstrap>
    func fetchBrand(endpoint: ServerEndpoint) async throws -> BrandConfig
    func fetchDashboardOverview(endpoint: ServerEndpoint, days: Int?, spaceSlug: String?) async throws -> DashboardOverview
    func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest
}

/// Conversations (`workspace-hub-chat` proxy) and host headless Agent Run lifecycle (`FDBNetworking`).
public protocol HubChatClientProtocol: Sendable {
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
}

public extension HubChatClientProtocol {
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

    /// Fail-explicit default: never fabricates a fake `canceled: true` receipt on unimplemented conformers.
    func cancelAgentRun(
        endpoint: ServerEndpoint,
        runID: String,
        reason: String?
    ) async throws -> CancelAgentRunResult {
        _ = (endpoint, runID, reason)
        throw FDBAppError.unexpected(typeName: "UnimplementedAgentRunAPI", detail: "cancelAgentRun")
    }
}

/// Human-in-the-loop (HITL) governance approvals inbox, detail, timeline, and idempotent decision contract (`FDBNetworking`).
public protocol ApprovalsClientProtocol: Sendable {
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
}

/// Knowledge spaces, VFS directory tree, markdown/text reading, bounded binary downloads, KB governance, and remote search (`FDBNetworking`).
public protocol SpacesClientProtocol: Sendable {
    func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary]
    func fetchSpaceTree(endpoint: ServerEndpoint, spaceSlug: String, path: String?) async throws -> [FileTreeNode]
    func fetchSpaceFile(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> FileContent
    func downloadSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String,
        maxBytes: Int
    ) async throws -> SpaceBinaryFile
    func fetchFileGovernance(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> KBFileGovernance?
    func search(endpoint: ServerEndpoint, query: String, spaceSlug: String?, limit: Int?) async throws -> [SearchHit]
}

public extension SpacesClientProtocol {
    func downloadSpaceFile(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String,
        maxBytes: Int
    ) async throws -> SpaceBinaryFile {
        _ = (endpoint, spaceSlug, path, maxBytes)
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

    func fetchFileGovernance(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        path: String
    ) async throws -> KBFileGovernance? {
        _ = (endpoint, spaceSlug, path)
        return nil
    }
}

/// Multi-dimensional tables schema, query, and record CRUD contract (`/api/v1/tables/*`).
public protocol TablesClientProtocol: Sendable {
    func listTables(endpoint: ServerEndpoint, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [TableSummary]
    func fetchTableSchema(endpoint: ServerEndpoint, tableID: String) async throws -> TableWithSchema
    func queryTableRecords(endpoint: ServerEndpoint, tableID: String, request: TableQueryRequest) async throws -> TableQueryResult
    func createTableRecord(endpoint: ServerEndpoint, tableID: String, request: CreateTableRecordRequest) async throws -> TableRecord
    func updateTableRecord(endpoint: ServerEndpoint, tableID: String, recordID: String, request: UpdateTableRecordRequest) async throws -> TableRecord
}

public extension TablesClientProtocol {
    func listTables(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        limit: Int?,
        offset: Int?
    ) async throws -> [TableSummary] {
        _ = (endpoint, spaceSlug, limit, offset)
        return []
    }

    func fetchTableSchema(endpoint: ServerEndpoint, tableID: String) async throws -> TableWithSchema {
        _ = (endpoint, tableID)
        throw FDBAppError.unexpected(typeName: "UnimplementedTablesAPI", detail: "fetchTableSchema")
    }

    func queryTableRecords(
        endpoint: ServerEndpoint,
        tableID: String,
        request: TableQueryRequest
    ) async throws -> TableQueryResult {
        _ = (endpoint, tableID, request)
        return TableQueryResult()
    }

    func createTableRecord(
        endpoint: ServerEndpoint,
        tableID: String,
        request: CreateTableRecordRequest
    ) async throws -> TableRecord {
        _ = (endpoint, tableID, request)
        throw FDBAppError.unexpected(typeName: "UnimplementedTablesAPI", detail: "createTableRecord")
    }

    func updateTableRecord(
        endpoint: ServerEndpoint,
        tableID: String,
        recordID: String,
        request: UpdateTableRecordRequest
    ) async throws -> TableRecord {
        _ = (endpoint, tableID, recordID, request)
        throw FDBAppError.unexpected(typeName: "UnimplementedTablesAPI", detail: "updateTableRecord")
    }
}

/// Optional Workspace Calendar plugin contract (`/api/v1/ext/routes/workspace-calendar/*`).
public protocol CalendarClientProtocol: Sendable {
    func listCalendars(endpoint: ServerEndpoint, spaceSlug: String?) async throws -> [WorkspaceCalendarSummary]
    func listCalendarEvents(
        endpoint: ServerEndpoint,
        start: String?,
        end: String?,
        timezone: String?,
        calendarID: String?,
        spaceSlug: String?,
        query: String?,
        limit: Int?
    ) async throws -> [CalendarEventItem]
    func createCalendarEvent(endpoint: ServerEndpoint, request: CreateCalendarEventRequest) async throws -> CalendarEventItem
    func fetchCalendarFreeBusy(endpoint: ServerEndpoint, request: CalendarFreeBusyRequest) async throws -> CalendarFreeBusyResult
    func findCalendarSlots(endpoint: ServerEndpoint, request: CalendarFindSlotsRequest) async throws -> CalendarFindSlotsResult
}

public extension CalendarClientProtocol {
    func listCalendars(endpoint: ServerEndpoint, spaceSlug: String?) async throws -> [WorkspaceCalendarSummary] {
        _ = (endpoint, spaceSlug)
        throw FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceCalendar)
    }

    func listCalendarEvents(
        endpoint: ServerEndpoint,
        start: String?,
        end: String?,
        timezone: String?,
        calendarID: String?,
        spaceSlug: String?,
        query: String?,
        limit: Int?
    ) async throws -> [CalendarEventItem] {
        _ = (endpoint, start, end, timezone, calendarID, spaceSlug, query, limit)
        throw FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceCalendar)
    }

    func createCalendarEvent(
        endpoint: ServerEndpoint,
        request: CreateCalendarEventRequest
    ) async throws -> CalendarEventItem {
        _ = (endpoint, request)
        throw FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceCalendar)
    }

    func fetchCalendarFreeBusy(
        endpoint: ServerEndpoint,
        request: CalendarFreeBusyRequest
    ) async throws -> CalendarFreeBusyResult {
        _ = (endpoint, request)
        throw FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceCalendar)
    }

    func findCalendarSlots(
        endpoint: ServerEndpoint,
        request: CalendarFindSlotsRequest
    ) async throws -> CalendarFindSlotsResult {
        _ = (endpoint, request)
        throw FDBAppError.pluginUnavailable(slug: FDBExtensionSlugs.workspaceCalendar)
    }
}

/// Space-scoped Ontology schemas, objects, link traversal, and action execution logs (`/api/v1/ontology/spaces/{slug}/*`).
public protocol OntologyClientProtocol: Sendable {
    func listOntologySchemas(endpoint: ServerEndpoint, spaceSlug: String) async throws -> [OntologySchemaRecord]
    func queryOntologyObjects(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        objectType: String,
        request: OntologyQueryObjectsRequest
    ) async throws -> OntologyQueryObjectsResult
    func fetchOntologyObject(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        objectType: String,
        objectID: String
    ) async throws -> OntologyObjectInstance
    func traverseOntologyLinks(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        linkType: String,
        request: OntologyTraverseLinksRequest
    ) async throws -> OntologyTraverseLinksResult
    func listOntologyActionExecutions(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String?,
        limit: Int?
    ) async throws -> [OntologyActionExecutionRecord]
    func batchQueryOntologyObjects(
        endpoint: ServerEndpoint,
        request: OntologyBatchQueryRequest
    ) async throws -> OntologyBatchQueryResult
}

public extension OntologyClientProtocol {
    func listOntologySchemas(endpoint: ServerEndpoint, spaceSlug: String) async throws -> [OntologySchemaRecord] {
        _ = (endpoint, spaceSlug)
        return []
    }

    func queryOntologyObjects(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        objectType: String,
        request: OntologyQueryObjectsRequest
    ) async throws -> OntologyQueryObjectsResult {
        _ = (endpoint, spaceSlug, request)
        return OntologyQueryObjectsResult(namespace: namespace, objectType: objectType)
    }

    func fetchOntologyObject(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        objectType: String,
        objectID: String
    ) async throws -> OntologyObjectInstance {
        _ = (endpoint, spaceSlug, namespace, objectType, objectID)
        throw FDBAppError.unexpected(typeName: "UnimplementedOntologyAPI", detail: "fetchOntologyObject")
    }

    func traverseOntologyLinks(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        linkType: String,
        request: OntologyTraverseLinksRequest
    ) async throws -> OntologyTraverseLinksResult {
        _ = (endpoint, spaceSlug)
        return OntologyTraverseLinksResult(
            namespace: namespace,
            linkPath: request.linkPath.isEmpty ? [linkType] : request.linkPath
        )
    }

    func listOntologyActionExecutions(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String?,
        limit: Int?
    ) async throws -> [OntologyActionExecutionRecord] {
        _ = (endpoint, spaceSlug, namespace, limit)
        return []
    }

    func batchQueryOntologyObjects(
        endpoint: ServerEndpoint,
        request: OntologyBatchQueryRequest
    ) async throws -> OntologyBatchQueryResult {
        _ = (endpoint, request)
        return OntologyBatchQueryResult(results: [])
    }
}

/// Dynamic plugin L1 Tone IR document loading, Ontology action execution, and controlled extension proxy routes (`FDBNetworking`).
public protocol PluginsToneIRClientProtocol: Sendable {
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

public extension PluginsToneIRClientProtocol {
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
        _ = (endpoint, spaceSlug, namespace, actionType, request)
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
        _ = (endpoint, path, method, queryItems, bodyData, idempotencyKey, extraHeaders)
        throw FDBAppError.pluginUnavailable(slug: slug, detail: "invokeExtensionRoute_unimplemented")
    }
}

// MARK: - Narrow ISP Offline FTS5 Search & WAL Maintenance Store Protocols

/// Entity category indexed in local `offline_search_fts` (`FDBPersistence`).
public enum OfflineSearchEntityKind: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case space
    case conversation
    case message
    case approval
}

/// Sub-millisecond local FTS5 search hit across cached spaces, conversations, messages, and approvals.
public struct OfflineSearchHit: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { "\(entityKind.rawValue):\(entityID)" }
    public let entityKind: OfflineSearchEntityKind
    public let entityID: String
    public let spaceSlug: String?
    public let title: String
    public let snippet: String
    public let score: Double

    public init(
        entityKind: OfflineSearchEntityKind,
        entityID: String,
        spaceSlug: String? = nil,
        title: String,
        snippet: String,
        score: Double
    ) {
        self.entityKind = entityKind
        self.entityID = entityID
        self.spaceSlug = spaceSlug
        self.title = title
        self.snippet = snippet
        self.score = score
    }
}

/// Narrow read-only local FTS5 full-text search contract (`FDBPersistence.SQLiteOfflineCacheStore`).
public protocol OfflineSearchStoreProtocol: Sendable {
    func searchOffline(serverID: String, query: String, limit: Int) async throws -> [OfflineSearchHit]
}

public extension OfflineSearchStoreProtocol {
    func searchOffline(serverID: String, query: String) async throws -> [OfflineSearchHit] {
        try await searchOffline(serverID: serverID, query: query, limit: 20)
    }
}

/// Summary returned after enforcing per-server SQLite disk quota limits.
public struct DiskQuotaReport: Sendable, Equatable, Hashable {
    public let bytesBefore: Int64
    public let bytesAfter: Int64
    public let evictedMessages: Int
    public let evictedConversations: Int
    public let evictedApprovals: Int

    public init(
        bytesBefore: Int64,
        bytesAfter: Int64,
        evictedMessages: Int = 0,
        evictedConversations: Int = 0,
        evictedApprovals: Int = 0
    ) {
        self.bytesBefore = bytesBefore
        self.bytesAfter = bytesAfter
        self.evictedMessages = evictedMessages
        self.evictedConversations = evictedConversations
        self.evictedApprovals = evictedApprovals
    }
}

/// Narrow SQLite WAL lifecycle & disk quota maintenance contract (`FDBPersistence.SQLiteOfflineCacheStore`).
public protocol OfflineMaintenanceStoreProtocol: Sendable {
    func checkpointWAL(serverID: String, truncate: Bool) async throws
    @discardableResult
    func enforceDiskQuota(serverID: String, maxBytes: Int64) async throws -> DiskQuotaReport
}

public extension OfflineMaintenanceStoreProtocol {
    func checkpointWAL(serverID: String) async throws {
        try await checkpointWAL(serverID: serverID, truncate: true)
    }

    @discardableResult
    func enforceDiskQuota(serverID: String) async throws -> DiskQuotaReport {
        try await enforceDiskQuota(serverID: serverID, maxBytes: 64 * 1_024 * 1_024)
    }
}
