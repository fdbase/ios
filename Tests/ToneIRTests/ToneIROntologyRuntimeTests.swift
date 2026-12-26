import FDBCore
import Foundation
import Testing
import ToneIR

private actor MockOntologyRuntimeAPIClient: FDBAPIClientProtocol {
    var batchQueryRequests: [OntologyBatchQueryRequest] = []
    var batchQueryHandler: @Sendable (OntologyBatchQueryRequest, Int) async throws -> OntologyBatchQueryResult = { _, _ in
        OntologyBatchQueryResult()
    }
    var actionCalls: [(spaceSlug: String, namespace: String, actionType: String, request: OntologyActionExecuteRequest)] = []
    var actionResponse: Result<OntologyActionExecuteResponse, any Error> = .success(
        OntologyActionExecuteResponse(executionID: "exec_ok", status: "succeeded")
    )
    var toneIRPayload: Data = Data()

    func setBatchQueryHandler(
        _ handler: @escaping @Sendable (OntologyBatchQueryRequest, Int) async throws -> OntologyBatchQueryResult
    ) {
        batchQueryHandler = handler
    }

    func setActionResponse(_ response: Result<OntologyActionExecuteResponse, any Error>) {
        actionResponse = response
    }

    func setToneIRPayload(_ data: Data) {
        toneIRPayload = data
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
        PairCodeRedeemResponse(result: PairCodeRedeemResult(desktopToken: "", user: UserProfile(id: "u1", username: "alice")))
    }
    func listOIDCProviders(baseURL: String) async throws -> [OIDCProvider] { [] }
    func exchangeDesktopOIDCCode(baseURL: String, request: DesktopExchangeRequest) async throws -> LoginResponse { LoginResponse() }
    func listSpaces(endpoint: ServerEndpoint) async throws -> [SpaceSummary] { [] }
    func fetchSpaceTree(endpoint: ServerEndpoint, spaceSlug: String, path: String?) async throws -> [FileTreeNode] { [] }
    func fetchSpaceFile(endpoint: ServerEndpoint, spaceSlug: String, path: String) async throws -> FileContent { FileContent() }
    func search(endpoint: ServerEndpoint, query: String, spaceSlug: String?, limit: Int?) async throws -> [SearchHit] { [] }
    func listConversations(endpoint: ServerEndpoint, spaceSlug: String?, limit: Int?, offset: Int?) async throws -> [ConversationSummary] { [] }
    func createConversation(endpoint: ServerEndpoint, request: CreateConversationRequest) async throws -> ConversationSummary {
        ConversationSummary(id: "c1", title: "新对话")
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
    func decideApproval(endpoint: ServerEndpoint, approvalID: String, decision: ApprovalDecision, idempotencyKey: String) async throws -> DecideApprovalResponse {
        DecideApprovalResponse(id: approvalID, status: .approved)
    }
    func fetchDashboardOverview(endpoint: ServerEndpoint, days: Int?, spaceSlug: String?) async throws -> DashboardOverview { DashboardOverview() }
    func fetchUIManifest(endpoint: ServerEndpoint) async throws -> UIManifest { UIManifest() }

    func fetchToneIRDocument(endpoint: ServerEndpoint, toneIREndpointPath: String, expectedExtensionID: String?) async throws -> Data {
        toneIRPayload
    }

    func batchQueryOntologyObjects(
        endpoint: ServerEndpoint,
        request: OntologyBatchQueryRequest
    ) async throws -> OntologyBatchQueryResult {
        batchQueryRequests.append(request)
        let callIndex = batchQueryRequests.count
        return try await batchQueryHandler(request, callIndex)
    }

    func executeOntologyAction(
        endpoint: ServerEndpoint,
        spaceSlug: String,
        namespace: String,
        actionType: String,
        request: OntologyActionExecuteRequest
    ) async throws -> OntologyActionExecuteResponse {
        actionCalls.append((spaceSlug, namespace, actionType, request))
        return try actionResponse.get()
    }
}

@Suite("ToneIROntologyRuntime")
struct ToneIROntologyRuntimeTests {
    private let endpoint = ServerEndpoint(serverID: "srv_ont_rt", baseURL: "https://workspace.example.com")

    @Test("OntologyObjectURI parses 2-segment and 3-segment URIs and rejects invalid schemes")
    func ontologyURIParsing() {
        let twoSeg = OntologyObjectURI.parse("ontology://crm/deal")
        #expect(twoSeg?.spaceSlug == nil)
        #expect(twoSeg?.namespace == "crm")
        #expect(twoSeg?.objectType == "deal")

        let threeSeg = OntologyObjectURI.parse("ontology://sales/crm/deal")
        #expect(threeSeg?.spaceSlug == "sales")
        #expect(threeSeg?.namespace == "crm")
        #expect(threeSeg?.objectType == "deal")

        #expect(OntologyObjectURI.parse("https://example.com/crm/deal") == nil)
        #expect(OntologyObjectURI.parse("ontology://onlyone") == nil)
        #expect(OntologyObjectURI.parse("") == nil)
    }

    @MainActor
    @Test("ToneIROntologyRuntime resolves dynamic MetricStrip aggregations and DataGridBlock rows via batch-query instead of '—'")
    func resolvesDynamicMetricsAndGridRowsViaBatchQuery() async throws {
        let docJSON = """
        {
          "schema_version": "tone.blocks/v1",
          "title": "销售漏斗",
          "blocks": [
            {
              "id": "kpi_sales",
              "type": "MetricStrip",
              "binding": {
                "ontology_uri": "ontology://sales/crm/deal",
                "metrics": [
                  { "label": "活跃商机", "field_key": "id", "aggregate": "count" },
                  { "label": "漏斗总额", "field_key": "amount", "aggregate": "sum" }
                ]
              }
            },
            {
              "id": "grid_deals",
              "type": "DataGridBlock",
              "title": "重点商机",
              "columns": [
                { "field_key": "title", "label": "商机名称" },
                { "field_key": "amount", "label": "金额" }
              ],
              "binding": {
                "source": "ontology://crm/deal"
              }
            }
          ]
        }
        """
        let document = try JSONDecoder().decode(ToneIRDocument.self, from: Data(docJSON.utf8))
        #expect(ToneIROntologyRuntime.documentHasDynamicBindings(document) == true)

        let api = MockOntologyRuntimeAPIClient()
        await api.setBatchQueryHandler { request, _ in
            var results: [OntologyBatchQueryItemResult] = []
            for (idx, q) in request.queries.enumerated() {
                if q.key?.hasPrefix("kpi_sales::") == true {
                    results.append(
                        OntologyBatchQueryItemResult(
                            key: q.key,
                            index: idx,
                            result: OntologyQueryObjectsResult(
                                namespace: q.namespace,
                                objectType: q.objectType,
                                total: 18,
                                aggregations: [
                                    "m_0": .int(18),
                                    "m_1": .double(245000.75),
                                ]
                            )
                        )
                    )
                } else if q.key?.hasPrefix("grid_deals::") == true {
                    results.append(
                        OntologyBatchQueryItemResult(
                            key: q.key,
                            index: idx,
                            result: OntologyQueryObjectsResult(
                                namespace: q.namespace,
                                objectType: q.objectType,
                                items: [
                                    OntologyObjectInstance(
                                        namespace: "crm",
                                        objectType: "deal",
                                        id: "deal_1",
                                        title: "华东云迁移",
                                        properties: ["amount": .int(120000)]
                                    ),
                                ],
                                total: 1
                            )
                        )
                    )
                }
            }
            return OntologyBatchQueryResult(results: results)
        }

        let runtime = ToneIROntologyRuntime(
            endpoint: endpoint,
            apiClient: api,
            defaultSpaceSlug: "revenue"
        )
        await runtime.resolveBindings(for: document)

        let requests = await api.batchQueryRequests
        #expect(requests.count == 1)
        #expect(requests[0].queries.count == 2)
        #expect(requests[0].queries[0].spaceSlug == "sales")
        #expect(requests[0].queries[0].aggregates.map(\.op) == ["count", "sum"])
        #expect(requests[0].queries[1].spaceSlug == "revenue")

        let metricBlock = document.blocks[0]
        let resolvedMetrics = try #require(runtime.metrics(for: metricBlock))
        #expect(resolvedMetrics.count == 2)
        #expect(resolvedMetrics[0] == ToneIRResolvedMetricEntry(label: "活跃商机", value: "18"))
        #expect(resolvedMetrics[1] == ToneIRResolvedMetricEntry(label: "漏斗总额", value: "245,000.75"))
        #expect(resolvedMetrics.allSatisfy { $0.value != "—" })

        let gridBlock = document.blocks[1]
        let resolvedRows = try #require(runtime.rows(for: gridBlock))
        #expect(resolvedRows.count == 1)
        #expect(resolvedRows[0] == [.string("华东云迁移"), .int(120000)])
    }

    @MainActor
    @Test("ToneIROntologyRuntime.executeAction invokes actions/*/execute and refreshes resolved metrics on success")
    func executeActionRefreshesDynamicBindings() async throws {
        let docJSON = """
        {
          "schema_version": "tone.blocks/v1",
          "blocks": [
            {
              "id": "kpi_pending",
              "type": "MetricStrip",
              "binding": {
                "ontology_uri": "ontology://ops/itsm/ticket",
                "metrics": [
                  { "label": "待处理工单", "field_key": "id", "aggregate": "count" }
                ]
              }
            }
          ]
        }
        """
        let document = try JSONDecoder().decode(ToneIRDocument.self, from: Data(docJSON.utf8))
        let api = MockOntologyRuntimeAPIClient()

        await api.setBatchQueryHandler { request, callCount in
            let countValue = callCount == 1 ? 5 : 4
            let key = request.queries.first?.key
            return OntologyBatchQueryResult(
                results: [
                    OntologyBatchQueryItemResult(
                        key: key,
                        index: 0,
                        result: OntologyQueryObjectsResult(
                            namespace: "itsm",
                            objectType: "ticket",
                            total: countValue,
                            aggregations: ["m_0": .int(Int64(countValue))]
                        )
                    ),
                ]
            )
        }

        let runtime = ToneIROntologyRuntime(endpoint: endpoint, apiClient: api, defaultSpaceSlug: "ops")
        await runtime.resolveBindings(for: document)
        #expect(runtime.metrics(for: document.blocks[0])?.first?.value == "5")

        let outcome = await runtime.executeAction(
            actionURI: "action://itsm/close_ticket",
            params: ["ticket_id": "t_42"],
            spaceSlug: "ops"
        )
        if case .succeeded = outcome {
            // Expected
        } else {
            Issue.record("Expected .succeeded, got \(outcome)")
        }

        let actionCalls = await api.actionCalls
        #expect(actionCalls.count == 1)
        #expect(actionCalls[0].spaceSlug == "ops")
        #expect(actionCalls[0].namespace == "itsm")
        #expect(actionCalls[0].actionType == "close_ticket")

        // Automatic post-action refresh updated metric from 5 -> 4
        #expect(await api.batchQueryRequests.count == 2)
        #expect(runtime.metrics(for: document.blocks[0])?.first?.value == "4")
    }

    @MainActor
    @Test("DynamicToneIRSlotController automatically hydrates ontologyRuntime after loading validated document")
    func dynamicSlotControllerHydratesOntologyRuntime() async throws {
        let docJSON = """
        {
          "schema_version": "tone.blocks/v1",
          "title": "采购看板",
          "blocks": [
            {
              "id": "po_kpi",
              "type": "MetricStrip",
              "binding": {
                "ontology_uri": "ontology://procurement/purchase_order",
                "metrics": [
                  { "label": "待审批订单", "field_key": "fld_order_id", "aggregate": "count" }
                ]
              }
            }
          ]
        }
        """
        let api = MockOntologyRuntimeAPIClient()
        await api.setToneIRPayload(Data(docJSON.utf8))
        await api.setBatchQueryHandler { request, _ in
            OntologyBatchQueryResult(
                results: [
                    OntologyBatchQueryItemResult(
                        key: request.queries.first?.key,
                        index: 0,
                        result: OntologyQueryObjectsResult(
                            namespace: "procurement",
                            objectType: "purchase_order",
                            total: 9,
                            aggregations: ["m_0": .int(9)]
                        )
                    ),
                ]
            )
        }

        let slot = UIManifestSlot(
            id: "po-board",
            slot: "nav.workspace",
            extensionID: "ext-procurement",
            title: "Procurement",
            renderTier: "l1_block",
            meta: UIManifestSlotMeta(
                toneIREndpoint: "/api/v1/ext/routes/ext-procurement/mobile/summary"
            )
        )
        let controller = DynamicToneIRSlotController(
            slot: slot,
            endpointPath: "/api/v1/ext/routes/ext-procurement/mobile/summary",
            endpoint: endpoint,
            apiClient: api
        )

        await controller.load()
        let loaded = try #require(controller.state.loadedDocument)
        let resolved = try #require(controller.ontologyRuntime.metrics(for: loaded.blocks[0]))
        #expect(resolved.first?.value == "9")
    }
}
