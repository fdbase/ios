import FDBCore
import FDBNetworking
import FDBSecurity
import Foundation
import os
import Testing

@Suite("URLSessionSSEClient & SSELineParser")
struct URLSessionSSEClientTests {
    @Test("SSELineParser parses multi-line data, event, id, retry, ignores pings, and extracts seq")
    func lineParserMultiLineAndComments() {
        var parser = SSELineParser()
        #expect(parser.feedLine(": ping heartbeat") == nil)
        #expect(parser.feedLine("id: 42") == nil)
        #expect(parser.feedLine("event: text_delta") == nil)
        #expect(parser.feedLine("retry: 2500") == nil)
        #expect(parser.feedLine("data: line one") == nil)
        #expect(parser.feedLine("data: line two") == nil)

        let frame = parser.feedLine("")
        #expect(
            frame == SSEFrame(
                id: "42",
                event: "text_delta",
                data: "line one\nline two",
                retryMs: 2500,
                seq: 42
            )
        )

        // JSON payload seq extraction when id header is absent
        #expect(parser.feedLine("event: message.created") == nil)
        #expect(parser.feedLine(#"data: {"seq": 99, "text": "hello"}"#) == nil)
        let jsonFrame = parser.feedLine("")
        #expect(jsonFrame?.seq == 99)
        #expect(jsonFrame?.event == "message.created")
    }

    @Test("FullJitterExponentialBackoff scales 1s -> 2s -> 4s -> 8s -> max 30s")
    func exponentialBackoffBounds() {
        let backoff = FullJitterExponentialBackoff(
            initialDelayMs: 1_000,
            maxDelayMs: 30_000,
            jitterProvider: { 1.0 }
        )
        #expect(backoff.nextDelayNanoseconds(attempt: 0) == 1_000_000_000)
        #expect(backoff.nextDelayNanoseconds(attempt: 1) == 2_000_000_000)
        #expect(backoff.nextDelayNanoseconds(attempt: 2) == 4_000_000_000)
        #expect(backoff.nextDelayNanoseconds(attempt: 3) == 8_000_000_000)
        #expect(backoff.nextDelayNanoseconds(attempt: 4) == 16_000_000_000)
        #expect(backoff.nextDelayNanoseconds(attempt: 5) == 30_000_000_000)
        #expect(backoff.nextDelayNanoseconds(attempt: 9) == 30_000_000_000)
    }

    @Test("SSE streams multi-line frames and reconnects with Last-Event-ID + after_seq")
    func sseReconnectCarriesLastEventIDAndAfterSeq() async throws {
        let host = "sse-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpoint = ServerEndpoint(serverID: "srv-\(host)", baseURL: "https://\(host)")
        let requests = OSAllocatedUnfairLock<[CapturedHTTPRequest]>(initialState: [])

        StubURLProtocol.register(host: host) { req in
            let attempt = requests.withLock { list -> Int in
                list.append(req)
                return list.count
            }
            if attempt == 1 {
                return StubHTTPResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        ": ping\n\n",
                        "id: 10\nevent: text_delta\ndata: Hello\ndata: World\n\n",
                    ]
                )
            }
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [
                    "id: 11\nevent: text_delta\ndata: Resumed\n\n",
                    "id: 12\nevent: shutdown\ndata: {}\n\n",
                ]
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        try await vault.saveBearerToken("fdb_sse_tok", for: endpoint.serverID)

        let sseClient = URLSessionSSEClient(
            session: StubURLProtocol.makeSession(),
            credentialVault: vault,
            backoff: FullJitterExponentialBackoff(initialDelayMs: 1, maxDelayMs: 5, jitterProvider: { 1.0 }),
            sleep: { _ in }
        )

        var frames: [SSEFrame] = []
        for try await frame in sseClient.streamConversationEvents(
            endpoint: endpoint,
            conversationID: "conv_1",
            afterSeq: 5,
            runID: "run_9"
        ) {
            frames.append(frame)
        }

        #expect(frames.count == 3)
        #expect(frames[0].data == "Hello\nWorld")
        #expect(frames[0].id == "10")
        #expect(frames[1].data == "Resumed")
        #expect(frames[2].event == "shutdown")

        let captured = requests.withLock { $0 }
        #expect(captured.count == 2)
        #expect(captured[0].url.path == "/api/v1/ext/routes/workspace-hub-chat/conversations/conv_1/events")
        #expect(captured[0].header("Authorization") == "Bearer fdb_sse_tok")
        #expect(captured[0].header("Last-Event-ID") == "5")
        #expect(captured[0].url.query?.contains("after_seq=5") == true)
        #expect(captured[0].url.query?.contains("run_id=run_9") == true)

        // Second attempt must resume from id=10 / after_seq=10 on the plugin proxy path
        #expect(captured[1].url.path == "/api/v1/ext/routes/workspace-hub-chat/conversations/conv_1/events")
        #expect(captured[1].header("Last-Event-ID") == "10")
        #expect(captured[1].url.query?.contains("after_seq=10") == true)
    }

    @Test("SSE immediately terminates without retrying on HTTP 401 and event: auth_revoked")
    func sseImmediateStopOn401AndAuthRevoked() async throws {
        // 1. HTTP 401 terminates immediately without retry
        let host401 = "sse401-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpoint401 = ServerEndpoint(serverID: "srv-\(host401)", baseURL: "https://\(host401)")
        let attempts401 = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: host401) { _ in
            attempts401.withLock { $0 += 1 }
            return StubHTTPResponse(statusCode: 401, json: #"{"status":401}"#)
        }
        defer { StubURLProtocol.unregister(host: host401) }

        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let sseClient = URLSessionSSEClient(
            session: StubURLProtocol.makeSession(),
            credentialVault: vault,
            sleep: { _ in }
        )

        var frames401: [SSEFrame] = []
        for try await frame in sseClient.streamAuthEvents(endpoint: endpoint401, lastEventID: nil) {
            frames401.append(frame)
        }
        #expect(attempts401.withLock { $0 } == 1)
        #expect(frames401.count == 1)
        #expect(frames401[0].event == URLSessionSSEClient.eventAuthRevoked)
        #expect(frames401[0].data.contains("401"))

        // 2. event: auth_revoked terminates immediately without retry
        let hostRevoked = "sserev-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpointRevoked = ServerEndpoint(serverID: "srv-\(hostRevoked)", baseURL: "https://\(hostRevoked)")
        let attemptsRevoked = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: hostRevoked) { _ in
            attemptsRevoked.withLock { $0 += 1 }
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: ["id: 1\nevent: auth_revoked\ndata: {\"reason\":\"kicked\"}\n\n"]
            )
        }
        defer { StubURLProtocol.unregister(host: hostRevoked) }

        var framesRevoked: [SSEFrame] = []
        for try await frame in sseClient.streamAuthEvents(endpoint: endpointRevoked, lastEventID: nil) {
            framesRevoked.append(frame)
        }
        #expect(attemptsRevoked.withLock { $0 } == 1)
        #expect(framesRevoked.count == 1)
        #expect(framesRevoked[0].event == "auth_revoked")
    }

    @Test("SSELifecycleController pauses stream in background and resumes when foreground returns")
    func sseLifecyclePauseAndResume() async throws {
        let host = "sselifecycle-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpoint = ServerEndpoint(serverID: "srv-\(host)", baseURL: "https://\(host)")
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: host) { _ in
            attempts.withLock { $0 += 1 }
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: ["id: 1\nevent: kill_switch\ndata: {}\n\n"]
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let lifecycle = SSELifecycleController(isForeground: false)
        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let sseClient = URLSessionSSEClient(
            session: StubURLProtocol.makeSession(),
            credentialVault: vault,
            lifecycleController: lifecycle,
            sleep: { _ in }
        )

        let consumer = Task<[SSEFrame], any Error> {
            var collected: [SSEFrame] = []
            for try await frame in sseClient.streamAuthEvents(endpoint: endpoint, lastEventID: nil) {
                collected.append(frame)
            }
            return collected
        }

        // While backgrounded, zero network calls should fire
        try await Task.sleep(nanoseconds: 25_000_000)
        #expect(attempts.withLock { $0 } == 0)

        // Return to foreground -> stream immediately connects and delivers frame
        await lifecycle.setForeground(true)
        let received = try await consumer.value
        #expect(attempts.withLock { $0 } == 1)
        #expect(received.first?.event == "kill_switch")
    }

    @Test("SSE fails closed immediately with 0 retries on SPKI pin mismatch and untrusted certificate")
    func sseFailsClosedOnSPKIPinMismatchAndUntrustedCertificate() async throws {
        // 1. SPKI pin mismatch throws FDBAppError.spkiPinMismatch with 0 retries
        let hostPin = "ssepin-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpointPin = ServerEndpoint(serverID: "srv-\(hostPin)", baseURL: "https://\(hostPin)")
        let attemptsPin = OSAllocatedUnfairLock<Int>(initialState: 0)

        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let pinningDelegate = SPKIPinningDelegate(credentialVault: vault)
        let expectedPin = "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let actualPin = "sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="

        StubURLProtocol.register(host: hostPin) { _ in
            attemptsPin.withLock { $0 += 1 }
            pinningDelegate.recordTLSError(
                .pinMismatch(
                    SPKIPinMismatchInfo(
                        host: hostPin,
                        subject: "CN=mitm",
                        expectedPins: [expectedPin],
                        actualSPKISHA256: actualPin
                    )
                ),
                forHost: hostPin
            )
            return StubHTTPResponse.failure(URLError(.cancelled))
        }
        defer { StubURLProtocol.unregister(host: hostPin) }

        let sseClient = URLSessionSSEClient(
            session: StubURLProtocol.makeSession(delegate: pinningDelegate),
            credentialVault: vault,
            pinningDelegate: pinningDelegate,
            sleep: { _ in }
        )

        do {
            for try await _ in sseClient.streamAuthEvents(endpoint: endpointPin, lastEventID: nil) {}
            Issue.record("Expected SSE stream to throw spkiPinMismatch")
        } catch let error as FDBAppError {
            #expect(error == .spkiPinMismatch(expected: expectedPin, actual: actualPin))
        }
        #expect(attemptsPin.withLock { $0 } == 1)

        // 2. Untrusted certificate (TOFU) throws FDBAppError.tlsError with 0 retries
        let hostTOFU = "ssetofu-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpointTOFU = ServerEndpoint(serverID: "srv-\(hostTOFU)", baseURL: "https://\(hostTOFU)")
        let attemptsTOFU = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: hostTOFU) { _ in
            attemptsTOFU.withLock { $0 += 1 }
            pinningDelegate.recordTLSError(
                .untrustedCertificate(
                    UntrustedCertificateInfo(host: hostTOFU, subject: "CN=selfsigned", spkiSHA256: actualPin)
                ),
                forHost: hostTOFU
            )
            return StubHTTPResponse.failure(URLError(.serverCertificateUntrusted))
        }
        defer { StubURLProtocol.unregister(host: hostTOFU) }

        do {
            for try await _ in sseClient.streamAuthEvents(endpoint: endpointTOFU, lastEventID: nil) {}
            Issue.record("Expected SSE stream to throw tlsError")
        } catch let error as FDBAppError {
            if case let .tlsError(detail) = error {
                #expect(detail?.contains("untrusted_certificate") == true)
            } else {
                Issue.record("Expected FDBAppError.tlsError, got \(error)")
            }
        }
        #expect(attemptsTOFU.withLock { $0 } == 1)
    }

    @Test("Conversation SSE rejects path traversal with 0 network hits and fails immediately with pluginUnavailable on HTTP 404/501")
    func sseRejectsTraversalAndFailsClosedWhenHubChatAbsent() async throws {
        let host = "sse404-\(UUID().uuidString.lowercased()).fdbase.test"
        let endpoint = ServerEndpoint(serverID: "srv-\(host)", baseURL: "https://\(host)")
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(host: host) { _ in
            attempts.withLock { $0 += 1 }
            return StubHTTPResponse(statusCode: 404, body: Data("404 page not found\n".utf8))
        }
        defer { StubURLProtocol.unregister(host: host) }

        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let sseClient = URLSessionSSEClient(
            session: StubURLProtocol.makeSession(),
            credentialVault: vault,
            sleep: { _ in }
        )

        // 1. Path traversal / injection conversationID MUST fail closed with 0 network calls
        for badID in ["../admin", "%2e%2e", "c1/events", "c1?x=1", ""] {
            do {
                for try await _ in sseClient.streamConversationEvents(
                    endpoint: endpoint,
                    conversationID: badID,
                    afterSeq: nil,
                    runID: nil
                ) {}
                Issue.record("Expected validation error for conversationID=\(badID)")
            } catch let error as FDBAppError {
                if case let .problem(problem) = error {
                    #expect(problem.status == 422)
                } else {
                    Issue.record("Expected 422 validation problem, got \(error)")
                }
            }
        }
        #expect(attempts.withLock { $0 } == 0)

        // 2. HTTP 404 on /api/v1/ext/routes/workspace-hub-chat/... MUST terminate immediately with 0 retries
        do {
            for try await _ in sseClient.streamConversationEvents(
                endpoint: endpoint,
                conversationID: "conv_missing",
                afterSeq: nil,
                runID: nil
            ) {}
            Issue.record("Expected pluginUnavailable error on 404")
        } catch let error as FDBAppError {
            if case let .pluginUnavailable(slug, _) = error {
                #expect(slug == FDBExtensionSlugs.workspaceHubChat)
            } else {
                Issue.record("Expected pluginUnavailable, got \(error)")
            }
        }
        #expect(attempts.withLock { $0 } == 1)
    }
}
