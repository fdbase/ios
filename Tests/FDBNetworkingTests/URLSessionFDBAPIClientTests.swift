import FDBCore
import FDBNetworking
import FDBSecurity
import Foundation
import os
import Testing

@Suite("URLSessionFDBAPIClient")
struct URLSessionFDBAPIClientTests {
    private static func makeHarness(
        unauthorizedHandler: @escaping UnauthorizedCoordinator.Handler = { _ in false },
        handler: @escaping StubURLProtocol.Handler
    ) -> (
        host: String,
        baseURL: String,
        endpoint: ServerEndpoint,
        vault: KeychainStore,
        pinningDelegate: SPKIPinningDelegate,
        client: URLSessionFDBAPIClient
    ) {
        let host = "api-\(UUID().uuidString.lowercased()).fdbase.test"
        let baseURL = "https://\(host)"
        let endpoint = ServerEndpoint(serverID: "srv-\(host)", baseURL: baseURL)
        StubURLProtocol.register(host: host, handler: handler)

        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let pinningDelegate = SPKIPinningDelegate(credentialVault: vault)
        let session = StubURLProtocol.makeSession(delegate: pinningDelegate)
        let client = URLSessionFDBAPIClient(
            session: session,
            credentialVault: vault,
            pinningDelegate: pinningDelegate,
            unauthorizedCoordinator: UnauthorizedCoordinator(handler: unauthorizedHandler)
        )
        return (host, baseURL, endpoint, vault, pinningDelegate, client)
    }

    @Test("Capabilities supports ETag 304 Not Modified, explicit User-Agent, and VersionSkewEvaluator")
    func capabilitiesETag304AndVersionSkew() async throws {
        let capturedRequests = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let h = Self.makeHarness { req in
            capturedRequests.withLock { $0.append(req) }
            if req.header("If-None-Match") == "\"caps-v1\"" {
                return StubHTTPResponse(statusCode: 304, headers: ["ETag": "\"caps-v1\""])
            }
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json", "ETag": "\"caps-v1\""],
                json: """
                {
                  "server_version": "0.9.0",
                  "api_version": "v1",
                  "min_mobile_version": "0.2.0",
                  "hard_block_below": "0.1.0",
                  "password_login_enabled": true,
                  "oidc_enabled": true,
                  "features": ["capabilities", "sessions", "pair_codes"]
                }
                """
            )
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let first = try await h.client.fetchCapabilities(baseURL: h.baseURL, ifNoneMatch: nil)
        #expect(first.notModified == false)
        #expect(first.etag == "\"caps-v1\"")
        #expect(first.value?.serverVersion == "0.9.0")
        #expect(first.value?.oidcEnabled == true)

        let second = try await h.client.fetchCapabilities(baseURL: h.baseURL, ifNoneMatch: first.etag)
        #expect(second.notModified == true)
        #expect(second.value == nil)
        #expect(second.etag == "\"caps-v1\"")

        let reqs = capturedRequests.withLock { $0 }
        #expect(reqs.count == 2)
        #expect(reqs[0].header("User-Agent") == URLSessionFDBAPIClient.defaultUserAgent)
        #expect(reqs[1].header("If-None-Match") == "\"caps-v1\"")

        // VersionSkewEvaluator integration
        let caps = try #require(first.value)
        #expect(try h.client.evaluateVersionSkew(clientVersion: "0.2.0", capabilities: caps) == .compatible)
        #expect(
            try h.client.evaluateVersionSkew(clientVersion: "0.1.5", capabilities: caps)
                == .warn(clientVersion: "0.1.5", recommendedMinVersion: "0.2.0")
        )
        #expect(throws: FDBAppError.versionHardBlocked(clientVersion: "0.0.9", requiredVersion: "0.1.0")) {
            _ = try h.client.evaluateVersionSkew(clientVersion: "0.0.9", capabilities: caps)
        }
    }

    @Test("Shell bootstrap automatically falls back in parallel when /shell/bootstrap returns 404")
    func shellBootstrap404Fallback() async throws {
        let hitPaths = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let h = Self.makeHarness { req in
            let path = req.url.path
            hitPaths.withLock { _ = $0.insert(path) }
            switch path {
            case "/api/v1/shell/bootstrap":
                return StubHTTPResponse(statusCode: 404, json: #"{"status":404,"title":"Not Found"}"#)
            case "/api/v1/brand":
                return StubHTTPResponse(statusCode: 200, json: #"{"brandName":"Acme Ops","brandNameZh":"星核"}"#)
            case "/api/v1/auth/me":
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"user":{"id":"u1","username":"alice","display_name":"Alice"},"auth_method":"bearer"}"#
                )
            case "/api/v1/spaces":
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"items":[{"id":"sp1","slug":"engineering","name":"Engineering"}]}"#
                )
            case "/api/v1/approvals/count":
                return StubHTTPResponse(statusCode: 200, json: #"{"count":3,"pending":3}"#)
            case "/api/v1/extensions/ui-manifest":
                return StubHTTPResponse(statusCode: 200, json: #"{"slots":[],"allowed_entry_origins":[]}"#)
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        try await h.vault.saveBearerToken("fdb_boot_token", for: h.endpoint.serverID)
        let res = try await h.client.fetchShellBootstrap(endpoint: h.endpoint, ifNoneMatch: nil)
        let bootstrap = try #require(res.value)

        #expect(bootstrap.brand.brandName == "Acme Ops")
        #expect(bootstrap.me?.user.username == "alice")
        #expect(bootstrap.spaces.map(\.slug) == ["engineering"])
        #expect(bootstrap.pendingApprovalsCount == 3)

        let paths = hitPaths.withLock { $0 }
        #expect(paths.contains("/api/v1/shell/bootstrap"))
        #expect(paths.contains("/api/v1/brand"))
        #expect(paths.contains("/api/v1/auth/me"))
        #expect(paths.contains("/api/v1/spaces"))
        #expect(paths.contains("/api/v1/approvals/count"))
        #expect(paths.contains("/api/v1/extensions/ui-manifest"))
    }

    @Test("Login captures Set-Cookie and session management/logout prefer Cookie over Bearer")
    func loginSetCookieAndSessionCookiePreference() async throws {
        let requests = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let h = Self.makeHarness { req in
            requests.withLock { $0.append(req) }
            switch (req.method, req.url.path) {
            case ("POST", "/api/v1/auth/login"):
                return StubHTTPResponse(
                    statusCode: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "fdbase_session=sess_cookie_live_42; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/; HttpOnly; SameSite=Lax",
                    ],
                    json: """
                    {
                      "session_id": "sid_1",
                      "desktop_token": "fdb_bearer_live_99",
                      "user": {"id": "u1", "username": "dahuang", "display_name": "Dahuang"}
                    }
                    """
                )
            case ("GET", "/api/v1/auth/me"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"user":{"id":"u1","username":"dahuang","display_name":"Dahuang"},"auth_method":"bearer"}"#
                )
            case ("GET", "/api/v1/auth/sessions"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"sessions":[{"id":"sid_1","client_label":"iPhone 17","client_kind":"mobile","current":true}]}"#
                )
            case ("DELETE", "/api/v1/auth/sessions/sid_2"):
                return StubHTTPResponse(statusCode: 200, json: #"{"deleted":true}"#)
            case ("POST", "/api/v1/auth/sessions/revoke-others"):
                return StubHTTPResponse(statusCode: 200, json: #"{"ok":true}"#)
            case ("POST", "/api/v1/auth/logout"):
                return StubHTTPResponse(statusCode: 200, json: #"{"ok":true}"#)
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let loginRes = try await h.client.login(
            endpoint: h.endpoint,
            request: LoginRequest(username: "dahuang", password: "secret", deviceName: "iPhone 17")
        )
        #expect(loginRes.desktopToken == "fdb_bearer_live_99")
        #expect(loginRes.sessionCookie == "sess_cookie_live_42")

        try await h.vault.saveCredentials(
            ServerCredentials(bearerToken: loginRes.desktopToken, sessionCookie: loginRes.sessionCookie),
            for: h.endpoint.serverID
        )

        _ = try await h.client.fetchAuthMe(endpoint: h.endpoint)
        let sessions = try await h.client.listAuthSessions(endpoint: h.endpoint)
        #expect(sessions.count == 1)
        #expect(sessions[0].clientLabel == "iPhone 17")
        #expect(sessions[0].current == true)
        #expect(try await h.client.revokeAuthSession(endpoint: h.endpoint, sessionID: "sid_2") == true)
        #expect(try await h.client.revokeOtherAuthSessions(endpoint: h.endpoint) == true)
        #expect(try await h.client.logout(endpoint: h.endpoint) == true)

        let captured = requests.withLock { $0 }
        let meReq = try #require(captured.first { $0.url.path == "/api/v1/auth/me" })
        #expect(meReq.header("Authorization") == "Bearer fdb_bearer_live_99")
        #expect(meReq.header("Cookie") == nil)

        for cookiePath in [
            "/api/v1/auth/sessions",
            "/api/v1/auth/sessions/sid_2",
            "/api/v1/auth/sessions/revoke-others",
            "/api/v1/auth/logout",
        ] {
            let req = try #require(captured.first { $0.url.path == cookiePath })
            #expect(req.header("Cookie") == "fdbase_session=sess_cookie_live_42")
            #expect(req.header("Authorization") == nil)
        }
    }

    @Test("Pair-code preview and redeem default enroll_node=false and capture token + Set-Cookie")
    func pairCodePreviewAndRedeem() async throws {
        let redeemBody = OSAllocatedUnfairLock<String>(initialState: "")
        let h = Self.makeHarness { req in
            switch req.url.path {
            case "/api/v1/auth/pair-codes/preview":
                return StubHTTPResponse(
                    statusCode: 200,
                    json: """
                    {
                      "org_name": "FDBase Labs",
                      "origin": "https://fdbase.corp.example",
                      "username": "alice",
                      "display_name": "Alice",
                      "expires_at": "2026-12-31T00:00:00Z"
                    }
                    """
                )
            case "/api/v1/auth/pair-codes/redeem":
                redeemBody.withLock { $0 = req.bodyString }
                return StubHTTPResponse(
                    statusCode: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "fdbase_session=pair_sess_777; Path=/; HttpOnly",
                    ],
                    json: """
                    {
                      "desktop_token": "fdb_paired_888",
                      "desktop_token_id": "tok_1",
                      "desktop_token_scopes": ["read", "write"],
                      "session_id": "sess_pair_1",
                      "user": {"id": "u1", "username": "alice", "display_name": "Alice"}
                    }
                    """
                )
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let preview = try await h.client.previewPairCode(baseURL: h.baseURL, code: "ONE_TIME_CODE")
        #expect(preview.orgName == "FDBase Labs")
        #expect(preview.username == "alice")

        let redeem = try await h.client.redeemPairCode(
            baseURL: h.baseURL,
            request: PairCodeRedeemRequest(code: "ONE_TIME_CODE", deviceID: "dev-ios-1", deviceName: "iPhone 17")
        )
        #expect(redeem.result.desktopToken == "fdb_paired_888")
        #expect(redeem.sessionCookie == "pair_sess_777")
        #expect(redeemBody.withLock { $0 }.contains("\"enroll_node\":false"))
    }

    @Test("Huma 422 / RFC 9457 problem+json decodes into FDBAppError.problem and maps to HumanError")
    func problemDetailAndHuma422Mapping() async throws {
        let h = Self.makeHarness { _ in
            StubHTTPResponse(
                statusCode: 422,
                headers: ["Content-Type": "application/problem+json"],
                json: """
                {
                  "type": "about:blank",
                  "code": "validation_failed",
                  "status": 422,
                  "title": "Unprocessable Entity",
                  "detail": "validation failed",
                  "request_id": "req_422_xyz",
                  "errors": [
                    {"location": "body.title", "message": "expected length >= 1", "value": ""}
                  ]
                }
                """
            )
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        do {
            _ = try await h.client.createConversation(
                endpoint: h.endpoint,
                request: CreateConversationRequest(title: "")
            )
            Issue.record("Expected 422 problem error")
        } catch let appError as FDBAppError {
            if case let .problem(problem) = appError {
                #expect(problem.status == 422)
                #expect(problem.code == "validation_failed")
                #expect(problem.requestID == "req_422_xyz")
                #expect(problem.errors.count == 1)
                let human = HumanErrorPresenter.present(appError, locale: .zh)
                #expect(human.recoveryAction == .fixInput)
                #expect(human.fieldErrors.first?.field == "title")
                #expect(human.fieldErrors.first?.label == "标题")
                #expect(human.diagnostic.contains("req_422_xyz"))
            } else {
                Issue.record("Expected FDBAppError.problem, got \(appError)")
            }
        }
    }

    @Test("Approval decide sends Idempotency-Key strictly in HTTP header and NEVER in JSON body")
    func approvalDecideHeaderOnlyIdempotencyKey() async throws {
        let captured = OSAllocatedUnfairLock<CapturedHTTPRequest?>(initialState: nil)
        let h = Self.makeHarness { req in
            captured.withLock { $0 = req }
            return StubHTTPResponse(
                statusCode: 200,
                json: #"{"id":"apr_1","status":"approved"}"#
            )
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let key = UUID().uuidString
        let res = try await h.client.decideApproval(
            endpoint: h.endpoint,
            approvalID: "apr_1",
            decision: ApprovalDecision(decision: .approve, note: "Looks good"),
            idempotencyKey: key
        )
        #expect(res.id == "apr_1")
        #expect(res.status == .approved)

        let req = try #require(captured.withLock { $0 })
        #expect(req.header("Idempotency-Key") == key)
        #expect(!req.bodyString.contains("idempotency_key"))
        #expect(req.bodyString.contains("\"decision\":\"approve\""))
    }

    @Test("Single-flight 401 gate coalesces concurrent 401 storms into exactly one refresh call")
    func singleFlight401GateCoalescesStorm() async throws {
        let refreshCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let vaultHolder = OSAllocatedUnfairLock<KeychainStore?>(initialState: nil)
        let serverIDHolder = OSAllocatedUnfairLock<String>(initialState: "")

        let h = Self.makeHarness(
            unauthorizedHandler: { serverID in
                refreshCalls.withLock { $0 += 1 }
                try? await Task.sleep(nanoseconds: 25_000_000)
                if let vault = vaultHolder.withLock({ $0 }) {
                    try? await vault.saveBearerToken("fdb_refreshed_token", for: serverID)
                }
                return true
            },
            handler: { req in
                if req.header("Authorization") == "Bearer fdb_refreshed_token" {
                    return StubHTTPResponse(statusCode: 200, json: #"{"items":[{"id":"s1","slug":"ops","name":"Ops"}]}"#)
                }
                return StubHTTPResponse(statusCode: 401, json: #"{"status":401,"code":"auth.token_expired"}"#)
            }
        )
        defer { StubURLProtocol.unregister(host: h.host) }

        vaultHolder.withLock { $0 = h.vault }
        serverIDHolder.withLock { $0 = h.endpoint.serverID }
        try await h.vault.saveBearerToken("fdb_expired_token", for: h.endpoint.serverID)

        let results = try await withThrowingTaskGroup(of: [SpaceSummary].self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await h.client.listSpaces(endpoint: h.endpoint)
                }
            }
            var collected: [[SpaceSummary]] = []
            for try await list in group {
                collected.append(list)
            }
            return collected
        }

        #expect(results.count == 5)
        #expect(results.allSatisfy { $0.first?.slug == "ops" })
        #expect(refreshCalls.withLock { $0 } == 1)
    }

    @Test("Spaces, tree, plain/JSON file, search, conversations, messages 202, stop, read & dashboard round-trip")
    func workspaceEndpointsRoundTrip() async throws {
        let h = Self.makeHarness { req in
            switch (req.method, req.url.path) {
            case ("GET", "/api/v1/health"):
                return StubHTTPResponse(statusCode: 200, json: #"{"status":"ok","version":"0.9.0"}"#)
            case ("GET", "/api/v1/spaces/eng/tree"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"entries":[{"rel_path":"docs/README.md","is_dir":false,"size_bytes":42}]}"#
                )
            case ("GET", "/api/v1/spaces/eng/file"):
                return StubHTTPResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "text/markdown; charset=utf-8", "ETag": "\"f1\""],
                    body: Data("# Hello FDBase".utf8)
                )
            case ("GET", "/api/v1/search"):
                #expect(req.url.query?.contains("q=README") == true)
                #expect(req.url.query?.contains("space=eng") == true)
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"items":[{"id":"h1","space_slug":"eng","title":"README","meta":{"rel_path":"docs/README.md"}}]}"#
                )
            case ("GET", "/api/v1/ext/routes/workspace-hub-chat/conversations"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"conversations":[{"id":"c1","title":"Ops Chat","unread_count":2,"pinned":true}]}"#
                )
            case ("GET", "/api/v1/ext/routes/workspace-hub-chat/conversations/unread-summary"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"total_unread":2,"conversations":[{"conversation_id":"c1","space_slug":"eng","title":"Ops Chat","last_seq":6,"last_read_seq":4,"unread_count":2}]}"#
                )
            case ("GET", "/api/v1/ext/routes/workspace-hub-chat/conversations/c1/messages"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"messages":[{"id":101,"conversation_id":"c1","sender_type":"agent","content_md":"Hi there","status":"complete","seq":5,"sent_at":"2026-12-25T10:00:00Z"}]}"#
                )
            case ("POST", "/api/v1/ext/routes/workspace-hub-chat/conversations/c1/messages"):
                #expect(req.bodyString.contains("\"content_md\":\"Ping\""))
                return StubHTTPResponse(
                    statusCode: 201,
                    json: #"{"id":102,"conversation_id":"c1","sender_type":"user","content_md":"Ping","status":"complete","seq":6,"sent_at":"2026-12-25T10:01:00Z"}"#
                )
            case ("POST", "/api/v1/ext/routes/workspace-hub-chat/conversations/c1/stop"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"conversation_id":"c1","cancelled_count":1,"runs_cancelled":1,"elapsed_ms":8,"all_stopped":true}"#
                )
            case ("POST", "/api/v1/ext/routes/workspace-hub-chat/conversations/c1/read"):
                #expect(req.bodyString.contains("\"last_read_seq\":6"))
                return StubHTTPResponse(statusCode: 200, json: #"{"unread_count":0}"#)
            case ("GET", "/api/v1/dashboard/overview"):
                return StubHTTPResponse(statusCode: 200, json: #"{"pending_approvals_count":4,"active_spaces_count":2}"#)
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let health = try await h.client.fetchHealth(baseURL: h.baseURL)
        #expect(health.status == "ok")

        let tree = try await h.client.fetchSpaceTree(endpoint: h.endpoint, spaceSlug: "eng", path: "docs")
        #expect(tree.first?.path == "docs/README.md")

        let file = try await h.client.fetchSpaceFile(endpoint: h.endpoint, spaceSlug: "eng", path: "docs/README.md")
        #expect(file.content == "# Hello FDBase")
        #expect(file.etag == "\"f1\"")

        let hits = try await h.client.search(endpoint: h.endpoint, query: "README", spaceSlug: "eng", limit: 10)
        #expect(hits.first?.path == "docs/README.md")

        let convs = try await h.client.listConversations(endpoint: h.endpoint, spaceSlug: nil, limit: 20, offset: 0)
        #expect(convs.first?.isPinned == true)

        let unread = try await h.client.fetchUnreadSummary(endpoint: h.endpoint, spaceSlug: nil)
        #expect(unread.totalUnread == 2)
        #expect(unread.items.first?.conversationID == "c1")
        #expect(unread.items.first?.unreadCount == 2)

        let msgs = try await h.client.listMessages(endpoint: h.endpoint, conversationID: "c1", afterSeq: nil, limit: 50)
        #expect(msgs.first?.id == "101")
        #expect(msgs.first?.conversationID == "c1")
        #expect(msgs.first?.role == .assistant)
        #expect(msgs.first?.content == "Hi there")
        #expect(msgs.first?.createdAt == "2026-12-25T10:00:00Z")

        let sendRes = try await h.client.sendMessage(
            endpoint: h.endpoint,
            conversationID: "c1",
            request: SendMessageRequest(content: "Ping")
        )
        #expect(sendRes.userMessage?.id == "102")
        #expect(sendRes.userMessage?.content == "Ping")
        #expect(sendRes.lastSeq == 6)

        #expect(try await h.client.stopConversation(endpoint: h.endpoint, conversationID: "c1") == true)
        #expect(try await h.client.markConversationRead(endpoint: h.endpoint, conversationID: "c1", lastReadSeq: 6) == true)

        let overview = try await h.client.fetchDashboardOverview(endpoint: h.endpoint, days: 7, spaceSlug: nil)
        #expect(overview.pendingApprovalsCount == 4)
    }

    @Test("SPKIPinningDelegate rejections map cleanly to FDBAppError.spkiPinMismatch and tlsError")
    func spkiRejectionErrorMapping() async throws {
        let h = Self.makeHarness { _ in
            StubHTTPResponse.failure(URLError(.cancelled))
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let expectedPin = "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let actualPin = "sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="
        h.pinningDelegate.recordTLSError(
            .pinMismatch(
                SPKIPinMismatchInfo(
                    host: h.host,
                    subject: "CN=mitm",
                    expectedPins: [expectedPin],
                    actualSPKISHA256: actualPin
                )
            ),
            forHost: h.host
        )

        do {
            _ = try await h.client.fetchHealth(baseURL: h.baseURL)
            Issue.record("Expected spkiPinMismatch error")
        } catch let error as FDBAppError {
            #expect(error == .spkiPinMismatch(expected: expectedPin, actual: actualPin))
            let human = HumanErrorPresenter.present(error)
            #expect(human.recoveryAction == .trustCertificate)
        }
    }

    @Test("OIDC providers, desktop exchange, approvals list/detail/timeline, and UI manifest round-trip")
    func oidcApprovalsAndManifestRoundTrip() async throws {
        let h = Self.makeHarness { req in
            switch (req.method, req.url.path) {
            case ("GET", "/api/v1/auth/oidc/providers"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"items":[{"slug":"okta","display_name":"Okta SSO","issuer_url":"https://id.corp.example"}]}"#
                )
            case ("POST", "/api/v1/auth/desktop/exchange"):
                return StubHTTPResponse(
                    statusCode: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "fdbase_session=oidc_sess_555; Path=/; HttpOnly",
                    ],
                    json: #"{"desktop_token":"fdb_oidc_tok_555","user":{"id":"u9","username":"sso_user"}}"#
                )
            case ("GET", "/api/v1/approvals"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"items":[{"id":"apr_9","title":"Rotate key","risk_level":"high","status":"pending"}]}"#
                )
            case ("GET", "/api/v1/approvals/apr_9"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"id":"apr_9","title":"Rotate key","risk_level":"high","status":"pending"}"#
                )
            case ("GET", "/api/v1/approvals/apr_9/timeline"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"items":[{"id":"tl_1","actor_name":"Alice","event":"approval.created","created_at":"2026-12-25T00:00:00Z"}]}"#
                )
            case ("GET", "/api/v1/extensions/ui-manifest"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"slots":[{"id":"slot_1","slot":"space.tab","extension":"ext.kb","title":"Docs"}],"allowed_entry_origins":["https://fdbase.corp.example"]}"#
                )
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let providers = try await h.client.listOIDCProviders(baseURL: h.baseURL)
        #expect(providers.first?.slug == "okta")
        #expect(providers.first?.issuer == "https://id.corp.example")

        let exchange = try await h.client.exchangeDesktopOIDCCode(
            baseURL: h.baseURL,
            request: DesktopExchangeRequest(code: "c1", codeVerifier: "v1", deviceName: "iPhone 17")
        )
        #expect(exchange.desktopToken == "fdb_oidc_tok_555")
        #expect(exchange.sessionCookie == "oidc_sess_555")

        let approvals = try await h.client.listApprovals(endpoint: h.endpoint, status: "pending", spaceSlug: nil, limit: 20, offset: 0)
        #expect(approvals.first?.riskLevel == .l3)

        let detail = try await h.client.fetchApproval(endpoint: h.endpoint, approvalID: "apr_9")
        #expect(detail.id == "apr_9")

        let timeline = try await h.client.fetchApprovalTimeline(endpoint: h.endpoint, approvalID: "apr_9")
        #expect(timeline.first?.approvalID == "apr_9")
        #expect(timeline.first?.actorName == "Alice")

        let manifest = try await h.client.fetchUIManifest(endpoint: h.endpoint)
        #expect(manifest.slots.first?.id == "slot_1")
    }

    @Test("Extension proxy routes /api/v1/ext/routes/<slug>/* resolve canonically, forward auth headers, and block traversal/spoofing")
    func extensionProxyRouteResolutionAndAuthPassthrough() async throws {
        // 1. Canonical route segment resolution
        let segments = try URLSessionFDBAPIClient.resolveExtensionRouteSegments(
            slug: "ext-pm",
            path: "/boards/b-1/milestones/"
        )
        #expect(segments == ["api", "v1", "ext", "routes", "ext-pm", "boards", "b-1", "milestones"])

        // Reject invalid slugs and traversal / malformed paths
        let invalidCases: [(slug: String, path: String)] = [
            ("", "/boards"),
            ("EXT-PM", "/boards"),
            ("../admin", "/boards"),
            ("ext_pm", "/boards"),
            ("ext-pm", "/../../admin/users"),
            ("ext-pm", "/boards/%2e%2e/secret"),
            ("ext-pm", "/boards/%252e%252e/secret"),
            ("ext-pm", "/boards\\..\\secret"),
            ("ext-pm", "/boards?injected=1"),
            ("ext-pm", "/boards/%ZZbad"),
        ]
        for bad in invalidCases {
            #expect(throws: FDBAppError.self) {
                _ = try URLSessionFDBAPIClient.resolveExtensionRouteSegments(slug: bad.slug, path: bad.path)
            }
        }

        // 2. End-to-end control-plane proxy invocation with Bearer auth & header-spoofing protection
        let capturedRequests = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let h = Self.makeHarness { req in
            capturedRequests.withLock { $0.append(req) }
            switch (req.method, req.url.path) {
            case ("GET", "/api/v1/ext/routes/ext-pm/boards/b-1/milestones"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"items":[{"id":"ms-1","title":"M1 接口联调封板","status":"at_risk"}]}"#
                )
            case ("POST", "/api/v1/ext/routes/ext-pm/items/item-1/transition"):
                return StubHTTPResponse(
                    statusCode: 202,
                    json: #"{"status":"pending_approval","approval_id":"apr_pm_1"}"#
                )
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        try await h.vault.saveBearerToken("fdb_pm_bearer_001", for: h.endpoint.serverID)
        let getData = try await h.client.invokeExtensionRoute(
            endpoint: h.endpoint,
            slug: "ext-pm",
            path: "/boards/b-1/milestones",
            method: "GET",
            queryItems: [URLQueryItem(name: "status", value: "at_risk")],
            extraHeaders: [
                "Authorization": "Bearer spoofed_token",
                "Cookie": "fdbase_session=spoofed_cookie",
                "X-Fdbase-User-Id": "spoofed-admin",
                "If-Match": "\"etag-v1\"",
            ]
        )
        #expect(String(data: getData, encoding: .utf8)?.contains("ms-1") == true)

        // 3. Cookie-only fallback + Idempotency-Key forwarding on mutation
        try await h.vault.saveCredentials(
            ServerCredentials(bearerToken: nil, sessionCookie: "pm_cookie_sess_9"),
            for: h.endpoint.serverID
        )
        let postData = try await h.client.invokeExtensionRoute(
            endpoint: h.endpoint,
            slug: "ext-pm",
            path: "items/item-1/transition",
            method: "POST",
            bodyData: Data(#"{"target_status":"in_review"}"#.utf8),
            idempotencyKey: "idem-pm-transition-01"
        )
        #expect(String(data: postData, encoding: .utf8)?.contains("apr_pm_1") == true)

        let reqs = capturedRequests.withLock { $0 }
        #expect(reqs.count == 2)

        let getReq = reqs[0]
        #expect(getReq.url.path == "/api/v1/ext/routes/ext-pm/boards/b-1/milestones")
        #expect(getReq.url.query == "status=at_risk")
        #expect(getReq.header("Authorization") == "Bearer fdb_pm_bearer_001")
        #expect(getReq.header("Cookie") == nil)
        #expect(getReq.header("X-Fdbase-User-Id") == nil)
        #expect(getReq.header("If-Match") == "\"etag-v1\"")
        #expect(getReq.header("Origin") == h.baseURL)
        #expect(getReq.header("User-Agent") == URLSessionFDBAPIClient.defaultUserAgent)

        let postReq = reqs[1]
        #expect(postReq.url.path == "/api/v1/ext/routes/ext-pm/items/item-1/transition")
        #expect(postReq.header("Cookie") == "fdbase_session=pm_cookie_sess_9")
        #expect(postReq.header("Authorization") == nil)
        #expect(postReq.header("Idempotency-Key") == "idem-pm-transition-01")
        #expect(postReq.header("Origin") == h.baseURL)
    }

    @Test("workspace-hub-chat trigger-run and Host Headless Agent Run API (/api/v1/agent/runs) wire parity")
    func hubChatTriggerRunAndHeadlessAgentRunsWireParity() async throws {
        let captured = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let h = Self.makeHarness { req in
            captured.withLock { $0.append(req) }
            switch (req.method, req.url.path) {
            case ("POST", "/api/v1/ext/routes/workspace-hub-chat/conversations/conv-9/trigger-run"):
                #expect(req.bodyString.contains("\"agent_slug\":\"architect\""))
                #expect(req.bodyString.contains("\"prompt\":\"Summarize Q4\""))
                return StubHTTPResponse(
                    statusCode: 202,
                    json: """
                    {
                      "run": {"run_id": "run-hc-1", "status": "queued", "summary": "Thinking..."},
                      "visibility_scope": {
                        "conversation_visibility": "space",
                        "guard_policy": "dec20_public_channel_intersection",
                        "effective_principals": ["space:sp-eng"],
                        "stripped_private_acl": true
                      },
                      "message": {
                        "id": 201,
                        "conversation_id": "conv-9",
                        "seq": 7,
                        "sender_type": "agent",
                        "content_md": "Thinking...",
                        "run_id": "run-hc-1",
                        "status": "streaming"
                      }
                    }
                    """
                )
            case ("POST", "/api/v1/agent/runs"):
                #expect(req.bodyString.contains("\"space_slug\":\"eng\""))
                #expect(req.bodyString.contains("\"prompt\":\"Audit build\""))
                return StubHTTPResponse(
                    statusCode: 200,
                    json: """
                    {
                      "run": {
                        "id": "run-host-1",
                        "org_id": "org-1",
                        "space_id": "sp-eng",
                        "conversation_id": "conv-9",
                        "owner_node": "node-1",
                        "engine": "pi",
                        "model_alias": "balanced",
                        "mode": "execute",
                        "status": "completed",
                        "execution_locality": "server_process",
                        "billing_mode": "byok_api",
                        "started_at": "2026-12-25T10:00:00Z"
                      },
                      "output": "Build green",
                      "timed_out": false
                    }
                    """
                )
            case ("GET", "/api/v1/agent/runs"):
                #expect(req.url.query?.contains("space_slug=eng") == true)
                #expect(req.url.query?.contains("conversation_id=conv-9") == true)
                return StubHTTPResponse(
                    statusCode: 200,
                    json: """
                    {
                      "items": [
                        {
                          "id": "run-host-1",
                          "org_id": "org-1",
                          "space_id": "sp-eng",
                          "conversation_id": "conv-9",
                          "engine": "pi",
                          "model_alias": "balanced",
                          "mode": "execute",
                          "status": "completed"
                        }
                      ]
                    }
                    """
                )
            case ("GET", "/api/v1/agent/runs/run-host-1"):
                return StubHTTPResponse(
                    statusCode: 200,
                    json: """
                    {
                      "run": {
                        "id": "run-host-1",
                        "org_id": "org-1",
                        "space_id": "sp-eng",
                        "engine": "pi",
                        "model_alias": "balanced",
                        "mode": "execute",
                        "status": "completed"
                      },
                      "output": "Build green"
                    }
                    """
                )
            case ("POST", "/api/v1/agent/runs/run-host-1/cancel"):
                #expect(req.bodyString.contains("\"reason\":\"user_canceled\""))
                return StubHTTPResponse(
                    statusCode: 200,
                    json: """
                    {
                      "run": {
                        "id": "run-host-1",
                        "org_id": "org-1",
                        "space_id": "sp-eng",
                        "engine": "pi",
                        "model_alias": "balanced",
                        "mode": "execute",
                        "status": "aborted"
                      },
                      "canceled": true
                    }
                    """
                )
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        try await h.vault.saveBearerToken("fdb_agent_tok", for: h.endpoint.serverID)

        let triggered = try await h.client.triggerConversationAgentRun(
            endpoint: h.endpoint,
            conversationID: "conv-9",
            request: TriggerAgentRunRequest(agentSlug: "architect", prompt: "Summarize Q4")
        )
        #expect(triggered.run.id == "run-hc-1")
        #expect(triggered.visibilityScope?.guardPolicy == "dec20_public_channel_intersection")
        #expect(triggered.visibilityScope?.strippedPrivateACL == true)
        #expect(triggered.message?.isStreaming == true)
        #expect(triggered.message?.seq == 7)

        let started = try await h.client.createAgentRun(
            endpoint: h.endpoint,
            request: CreateAgentRunRequest(spaceSlug: "eng", conversationID: "conv-9", prompt: "Audit build", wait: true)
        )
        #expect(started.run.id == "run-host-1")
        #expect(started.output == "Build green")

        let runs = try await h.client.listAgentRuns(
            endpoint: h.endpoint,
            spaceID: nil,
            spaceSlug: "eng",
            conversationID: "conv-9",
            status: nil,
            limit: 10,
            offset: 0
        )
        #expect(runs.count == 1)
        #expect(runs[0].id == "run-host-1")

        let detail = try await h.client.getAgentRun(endpoint: h.endpoint, runID: "run-host-1")
        #expect(detail.output == "Build green")

        let canceled = try await h.client.cancelAgentRun(
            endpoint: h.endpoint,
            runID: "run-host-1",
            reason: "user_canceled"
        )
        #expect(canceled.canceled == true)
        #expect(canceled.run.status == "aborted")

        // Ensure ZERO legacy /api/v1/conversations* requests were ever sent
        let allPaths = captured.withLock { $0.map(\.url.path) }
        #expect(allPaths.allSatisfy { !$0.hasPrefix("/api/v1/conversations") })
    }

    @Test("Chat & Headless Agent Run path segments reject traversal/injection with 0 network requests, and unmounted plugin maps to pluginUnavailable")
    func pathSanitizationAndPluginUnavailableMapping() async throws {
        let networkHits = OSAllocatedUnfairLock<Int>(initialState: 0)
        let h = Self.makeHarness { req in
            networkHits.withLock { $0 += 1 }
            if req.url.path.hasPrefix("/api/v1/ext/routes/workspace-hub-chat") {
                return StubHTTPResponse(
                    statusCode: 404,
                    headers: ["Content-Type": "text/plain; charset=utf-8"],
                    body: Data("404 page not found\n".utf8)
                )
            }
            return StubHTTPResponse(statusCode: 404)
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let badIDs = ["", " ", "c1/../../admin", "..", "%2e%2e", "%252e%252e", "c1\\x", "c1?foo=bar", "c1#frag", "c1\n"]
        for bad in badIDs {
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.listMessages(endpoint: h.endpoint, conversationID: bad, afterSeq: nil, limit: nil)
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.getAgentRun(endpoint: h.endpoint, runID: bad)
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.cancelAgentRun(endpoint: h.endpoint, runID: bad, reason: nil)
            }
        }
        #expect(networkHits.withLock { $0 } == 0)

        // Unmounted workspace-hub-chat plugin 404 maps cleanly to FDBAppError.pluginUnavailable
        do {
            _ = try await h.client.listConversations(endpoint: h.endpoint, spaceSlug: nil, limit: nil, offset: nil)
            Issue.record("Expected pluginUnavailable")
        } catch let error as FDBAppError {
            if case let .pluginUnavailable(slug, _) = error {
                #expect(slug == FDBExtensionSlugs.workspaceHubChat)
                let human = HumanErrorPresenter.present(error, locale: .zh)
                #expect(human.recoveryAction == .contactAdmin)
                #expect(!human.title.contains("404"))
            } else {
                Issue.record("Expected .pluginUnavailable, got \(error)")
            }
        }
    }

    @Test("UIManifest discovers workspace-hub-chat via extensions, capabilities, and slots, and honors explicit disabled status")
    func uiManifestWorkspaceHubChatDiscovery() async throws {
        // 1. Active workspace-hub-chat extension
        let activeJSON = """
        {
          "version": 4,
          "profile": "workspace",
          "etag": "\\"m-v4\\"",
          "capabilities": {"fts": true, "wire_v2": true},
          "extensions": [
            {"slug": "workspace-hub-chat", "enabled": true, "status": "ready", "capabilities": ["cap.workspace.hub-chat/v1"]}
          ],
          "slots": []
        }
        """
        let activeManifest = try JSONDecoder().decode(UIManifest.self, from: Data(activeJSON.utf8))
        #expect(activeManifest.profile == "workspace")
        #expect(activeManifest.isWorkspaceHubChatAvailable() == true)

        // 2. Slim fde server without workspace-hub-chat
        let fdeJSON = """
        {
          "version": 2,
          "profile": "fde",
          "capabilities": {"fts": true, "native_tools": true, "wire_v2": true},
          "extensions": [
            {"slug": "ext-vfs", "enabled": true, "status": "active"},
            {"slug": "ext-tables", "enabled": true, "status": "active"}
          ],
          "slots": []
        }
        """
        let fdeManifest = try JSONDecoder().decode(UIManifest.self, from: Data(fdeJSON.utf8))
        #expect(fdeManifest.isWorkspaceHubChatAvailable() == false)

        // 3. Explicitly disabled extension overrides stale capability/slot flags
        let disabledManifest = UIManifest(
            capabilities: ["workspace-hub-chat": true],
            extensions: [UIManifestExtension(slug: "workspace-hub-chat", enabled: false, status: "stopped")],
            slots: [
                UIManifestSlot(
                    id: "workspace-hub-chat-nav",
                    slot: "nav.workspace",
                    extensionID: "workspace-hub-chat",
                    title: "Hub Chat",
                    entryURL: "/apps/workspace-hub-chat/index.html"
                ),
            ]
        )
        #expect(disabledManifest.isWorkspaceHubChatAvailable() == false)

        // 4. Capability-only discovery via cap.workspace.hub-chat/v1
        let capOnlyManifest = UIManifest(capabilities: [FDBExtensionSlugs.workspaceHubChatCapability: true])
        #expect(capOnlyManifest.isWorkspaceHubChatAvailable() == true)
    }

    @Test("fetchToneIRDocument sends authenticated GET to validated plugin route and blocks cross-plugin or traversal paths")
    func fetchToneIRDocumentSecurityAndWireParity() async throws {
        let captured = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let h = Self.makeHarness { req in
            captured.withLock { $0.append(req) }
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                json: #"{"schema_version":"tone.blocks/v1","title":"日程","blocks":[{"id":"m1","type":"MetricStrip"}]}"#
            )
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        try await h.vault.saveBearerToken("fdb_tok_toneir", for: h.endpoint.serverID)

        let data = try await h.client.fetchToneIRDocument(
            endpoint: h.endpoint,
            toneIREndpointPath: "/api/v1/ext/routes/workspace-calendar/mobile/summary?days=7",
            expectedExtensionID: "workspace-calendar"
        )
        #expect(!data.isEmpty)
        let reqs = captured.withLock { $0 }
        #expect(reqs.count == 1)
        #expect(reqs[0].method == "GET")
        #expect(reqs[0].url.path == "/api/v1/ext/routes/workspace-calendar/mobile/summary")
        #expect(reqs[0].url.query == "days=7")
        #expect(reqs[0].header("Authorization") == "Bearer fdb_tok_toneir")

        // Cross-plugin and absolute URL MUST throw before touching the network
        let blockedPaths = [
            "/api/v1/ext/routes/workspace-projects/mobile/summary",
            "https://evil.example/api/v1/ext/routes/workspace-calendar/mobile/summary",
            "//evil.example/api/v1/ext/routes/workspace-calendar/mobile/summary",
            "/api/v1/ext/routes/workspace-calendar/../secret/summary",
        ]
        for bad in blockedPaths {
            do {
                _ = try await h.client.fetchToneIRDocument(
                    endpoint: h.endpoint,
                    toneIREndpointPath: bad,
                    expectedExtensionID: "workspace-calendar"
                )
                Issue.record("Expected bad tone_ir_endpoint '\(bad)' to throw")
            } catch {
                // Expected validation failure
            }
        }
        #expect(captured.withLock { $0.count } == 1)
    }

    @Test("executeOntologyAction calls canonical host execute endpoint and decodes both 200 OK and 202 Accepted HITL responses")
    func executeOntologyActionWireParityAndHITL() async throws {
        let captured = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])
        let h = Self.makeHarness { req in
            captured.withLock { $0.append(req) }
            if req.url.path.hasSuffix("/approve_discount/execute") {
                return StubHTTPResponse(
                    statusCode: 202,
                    headers: ["Content-Type": "application/json"],
                    json: """
                    {
                      "execution_id": "exec_202",
                      "action_uri": "action://crm/approve_discount",
                      "namespace": "crm",
                      "action_type": "approve_discount",
                      "status": "pending_approval",
                      "requires_approval": true,
                      "approval_id": "apv_9001"
                    }
                    """
                )
            }
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                json: #"{"execution_id":"exec_200","status":"succeeded"}"#
            )
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        try await h.vault.saveBearerToken("fdb_tok_ont", for: h.endpoint.serverID)

        let hitlResp = try await h.client.executeOntologyAction(
            endpoint: h.endpoint,
            spaceSlug: "sales",
            namespace: "crm",
            actionType: "approve_discount",
            request: OntologyActionExecuteRequest(parameters: ["deal_id": .string("d_1")])
        )
        #expect(hitlResp.isPendingApproval == true)
        #expect(hitlResp.approvalID == "apv_9001")
        #expect(hitlResp.executionID == "exec_202")

        let okResp = try await h.client.executeOntologyAction(
            endpoint: h.endpoint,
            spaceSlug: "sales",
            namespace: "crm",
            actionType: "sync_notes",
            request: OntologyActionExecuteRequest(parameters: ["note": .string("done")])
        )
        #expect(okResp.isPendingApproval == false)
        #expect(okResp.status == "succeeded")

        let reqs = captured.withLock { $0 }
        #expect(reqs.count == 2)
        #expect(reqs[0].method == "POST")
        #expect(reqs[0].url.path == "/api/v1/ontology/spaces/sales/namespaces/crm/actions/approve_discount/execute")
        #expect(reqs[0].header("Authorization") == "Bearer fdb_tok_ont")
    }

    @Test("All path-interpolated endpoints enforce validateSinglePathSegment with 0 network requests")
    func allPathSegmentsRejectTraversalBeforeNetwork() async throws {
        let networkHits = OSAllocatedUnfairLock<Int>(initialState: 0)
        let h = Self.makeHarness { _ in
            networkHits.withLock { $0 += 1 }
            return StubHTTPResponse(statusCode: 200, json: "{}")
        }
        defer { StubURLProtocol.unregister(host: h.host) }

        let badSegments = ["", " ", "..", "../admin", "%2e%2e", "%252e%252e", "seg/nested", "seg\\nested", "seg?x=1", "seg#frag"]
        for bad in badSegments {
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.revokeAuthSession(endpoint: h.endpoint, sessionID: bad)
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.fetchSpaceTree(endpoint: h.endpoint, spaceSlug: bad, path: nil)
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.fetchSpaceFile(endpoint: h.endpoint, spaceSlug: bad, path: "README.md")
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.fetchApproval(endpoint: h.endpoint, approvalID: bad)
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.fetchApprovalTimeline(endpoint: h.endpoint, approvalID: bad)
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.decideApproval(
                    endpoint: h.endpoint,
                    approvalID: bad,
                    decision: ApprovalDecision(decision: .approve),
                    idempotencyKey: UUID().uuidString
                )
            }
            await #expect(throws: FDBAppError.self) {
                _ = try await h.client.rotateAPIToken(endpoint: h.endpoint, tokenID: bad)
            }
        }
        #expect(networkHits.withLock { $0 } == 0)
    }

    @Test("HTTP 429 Retry-After and idempotent GET/Idempotency-Key transient retry without duplicating non-idempotent POST")
    func retryAfterAndIdempotentTransientRetryPolicy() async throws {
        let host = "api-retry-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpoint = ServerEndpoint(serverID: "srv-\(host)", baseURL: "https://\(host)")
        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        try await vault.saveBearerToken("fdb_retry_tok", for: endpoint.serverID)

        let pathCounts = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
        let sleptDurations = OSAllocatedUnfairLock<[UInt64]>(initialState: [])

        StubURLProtocol.register(host: host) { req in
            let key = "\(req.method) \(req.url.path)"
            let attempt = pathCounts.withLock { dict -> Int in
                let next = (dict[key] ?? 0) + 1
                dict[key] = next
                return next
            }

            switch (req.method, req.url.path) {
            case ("GET", "/api/v1/spaces"):
                if attempt == 1 {
                    return StubHTTPResponse(
                        statusCode: 429,
                        headers: ["Content-Type": "application/json", "Retry-After": "2"],
                        json: #"{"status":429,"title":"Too Many Requests"}"#
                    )
                }
                if attempt == 2 {
                    return StubHTTPResponse.failure(URLError(.networkConnectionLost))
                }
                return StubHTTPResponse(statusCode: 200, json: #"{"items":[{"id":"s1","slug":"eng","name":"Eng"}]}"#)

            case ("POST", "/api/v1/approvals/apr_retry/decide"):
                if attempt == 1 {
                    return StubHTTPResponse(statusCode: 503, json: #"{"status":503}"#)
                }
                return StubHTTPResponse(statusCode: 200, json: #"{"id":"apr_retry","status":"approved"}"#)

            case ("POST", "/api/v1/ext/routes/workspace-hub-chat/conversations/c1/messages"):
                // Non-idempotent POST without Idempotency-Key MUST NOT auto-retry on 503
                return StubHTTPResponse(statusCode: 503, json: #"{"status":503,"title":"Service Unavailable"}"#)

            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = URLSessionFDBAPIClient(
            session: StubURLProtocol.makeSession(),
            credentialVault: vault,
            maxIdempotentRetries: 2,
            retrySleep: { ns in
                sleptDurations.withLock { $0.append(ns) }
            }
        )

        // 1. Idempotent GET recovers from 429 Retry-After: 2 + transient networkConnectionLost
        let spaces = try await client.listSpaces(endpoint: endpoint)
        #expect(spaces.map(\.slug) == ["eng"])
        #expect(pathCounts.withLock { $0["GET /api/v1/spaces"] } == 3)
        #expect(sleptDurations.withLock { $0.first } == 2_000_000_000)

        // 2. Mutation carrying explicit Idempotency-Key safely retries 503
        let approved = try await client.decideApproval(
            endpoint: endpoint,
            approvalID: "apr_retry",
            decision: ApprovalDecision(decision: .approve),
            idempotencyKey: UUID().uuidString
        )
        #expect(approved.status == .approved)
        #expect(pathCounts.withLock { $0["POST /api/v1/approvals/apr_retry/decide"] } == 2)

        // 3. Non-idempotent POST without Idempotency-Key fails immediately after 1 attempt
        await #expect(throws: FDBAppError.self) {
            _ = try await client.sendMessage(
                endpoint: endpoint,
                conversationID: "c1",
                request: SendMessageRequest(content: "Do not duplicate")
            )
        }
        #expect(pathCounts.withLock { $0["POST /api/v1/ext/routes/workspace-hub-chat/conversations/c1/messages"] } == 1)
    }

    @Test("API token rotation (/api-tokens/{id}/rotate + /tokens fallback), refreshCredentials, and attachTokenRotationHandler")
    func apiTokenRotationAndAutomatic401Recovery() async throws {
        let host = "api-rotate-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpoint = ServerEndpoint(serverID: "srv-\(host)", baseURL: "https://\(host)")
        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let coordinator = UnauthorizedCoordinator()
        let requests = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])

        StubURLProtocol.register(host: host) { req in
            requests.withLock { $0.append(req) }
            switch (req.method, req.url.path) {
            case ("POST", "/api/v1/auth/api-tokens/tok_legacy/rotate"):
                // Simulate older server where /api-tokens/ is unmounted (plain-text 404)
                return StubHTTPResponse(
                    statusCode: 404,
                    headers: ["Content-Type": "text/plain"],
                    body: Data("404 page not found\n".utf8)
                )
            case ("POST", "/api/v1/auth/tokens/tok_legacy/rotate"):
                #expect(req.header("Cookie") == "fdbase_session=sess_cookie_rot")
                return StubHTTPResponse(
                    statusCode: 200,
                    json: #"{"desktop_token":"fdb_rotated_live_777","desktop_token_id":"tok_next","desktop_token_expires_at":"2027-01-01T00:00:00Z","desktop_token_scopes":["read","write"]}"#
                )
            case ("GET", "/api/v1/spaces"):
                if req.header("Authorization") == "Bearer fdb_rotated_live_777" {
                    return StubHTTPResponse(statusCode: 200, json: #"{"items":[{"id":"s1","slug":"rotated-ok","name":"Rotated"}]}"#)
                }
                return StubHTTPResponse(statusCode: 401, json: #"{"status":401}"#)
            default:
                return StubHTTPResponse(statusCode: 404)
            }
        }
        defer { StubURLProtocol.unregister(host: host) }

        let client = URLSessionFDBAPIClient(
            session: StubURLProtocol.makeSession(),
            credentialVault: vault,
            unauthorizedCoordinator: coordinator,
            clientVersion: "1.3.0"
        )
        await client.attachTokenRotationHandler { serverID in
            serverID == endpoint.serverID ? endpoint : nil
        }

        try await vault.saveCredentials(
            ServerCredentials(
                bearerToken: "fdb_stale_tok_000",
                sessionCookie: "sess_cookie_rot",
                refreshHint: "tok_legacy",
                spkiPins: ["sha256/pin_preserved"]
            ),
            for: endpoint.serverID
        )

        let spaces = try await client.listSpaces(endpoint: endpoint)
        #expect(spaces.map(\.slug) == ["rotated-ok"])

        let updatedCreds = try #require(try await vault.readCredentials(for: endpoint.serverID))
        #expect(updatedCreds.bearerToken == "fdb_rotated_live_777")
        #expect(updatedCreds.refreshHint == "tok_next")
        #expect(updatedCreds.spkiPins == ["sha256/pin_preserved"])

        let captured = requests.withLock { $0 }
        #expect(captured.first?.header("User-Agent") == "FDBase-iOS/1.3.0 (iOS; Apple)")
    }

    @Test("evaluateVersionSkew hard-blocks unsupported major api_version (e.g. v2)")
    func evaluateVersionSkewBlocksIncompatibleAPIVersion() async throws {
        let h = Self.makeHarness { _ in StubHTTPResponse(statusCode: 200, json: "{}") }
        defer { StubURLProtocol.unregister(host: h.host) }

        let v2Caps = ServerCapabilities(
            serverVersion: "2.0.0",
            apiVersion: "v2",
            minMobileVersion: "2.0.0",
            hardBlockBelow: "2.0.0"
        )
        #expect(throws: FDBAppError.versionHardBlocked(clientVersion: "1.0.0", requiredVersion: "2.0.0")) {
            _ = try h.client.evaluateVersionSkew(clientVersion: "1.0.0", capabilities: v2Caps)
        }
    }
}
