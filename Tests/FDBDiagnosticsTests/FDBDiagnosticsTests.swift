import FDBCore
import FDBDiagnostics
import Foundation
import Testing

private struct GoldenVectorFile: Decodable {
    let schemaVersion: String
    let cases: [GoldenVectorCase]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case cases
    }
}

private struct GoldenVectorCase: Decodable {
    let id: String
    let category: String
    let input: String
    let expected: String
    let mustNotContain: [String]

    private enum CodingKeys: String, CodingKey {
        case id
        case category
        case input
        case expected
        case mustNotContain = "must_not_contain"
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: String
        let wireVersion: String?
        let body: Data
    }

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        var recorded: [RecordedRequest] = []
        var statusCode: Int = 200
        var responseData: Data = Data("{\"ok\":true,\"ticket_code\":\"FDB-2026-8842\"}".utf8)

        func reset(statusCode: Int = 200, responseData: Data? = nil) {
            lock.lock()
            defer { lock.unlock() }
            recorded = []
            self.statusCode = statusCode
            if let responseData {
                self.responseData = responseData
            }
        }

        func append(_ req: RecordedRequest) -> (Int, Data) {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(req)
            return (statusCode, responseData)
        }

        func snapshot() -> [RecordedRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    static let state = State()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let bodyData = readBody(from: request)
        let recorded = RecordedRequest(
            method: request.httpMethod ?? "",
            url: request.url?.absoluteString ?? "",
            wireVersion: request.value(forHTTPHeaderField: "X-FDB-Wire-Version"),
            body: bodyData
        )
        let (code, data) = Self.state.append(recorded)
        let fallbackURL = URL(string: DiagnosticsPreferencesSnapshot.defaultIngestBaseURL)!
        let response = HTTPURLResponse(
            url: request.url ?? fallbackURL,
            statusCode: code,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private func locateRepoRoot() -> URL {
    var current = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0..<8 {
        let candidate = current.appendingPathComponent("shared/contracts/diagnostics-redaction-golden.json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            return current
        }
        current = current.deletingLastPathComponent()
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
}

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fdb-diag-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

@Suite("FDBDiagnostics 跨端黄金脱敏、并发存储、离线熔断与 Wire v1 契约", .serialized)
struct FDBDiagnosticsTests {
    @Test("100% 通过 shared/contracts/diagnostics-redaction-golden.json 全量 8 组脱敏黄金向量")
    func passesAllGoldenRedactionVectors() throws {
        let repoRoot = locateRepoRoot()
        let goldenURL = repoRoot.appendingPathComponent("shared/contracts/diagnostics-redaction-golden.json")
        let data = try Data(contentsOf: goldenURL)
        let golden = try JSONDecoder().decode(GoldenVectorFile.self, from: data)

        #expect(golden.schemaVersion == "fdbase.diagnostics.redaction.golden/v1")
        #expect(golden.cases.count == 8)

        let redactor = DiagnosticsRedactor()
        for vector in golden.cases {
            let actual = redactor.redact(vector.input)
            #expect(actual == vector.expected, "Golden case '\(vector.id)' mismatch")
            for forbidden in vector.mustNotContain {
                #expect(!actual.contains(forbidden), "Golden case '\(vector.id)' leaked '\(forbidden)'")
            }
        }
    }

    @Test("DiagnosticsStore 默认偏好、重置匿名 ID、并发读写与 24h 遥测节流")
    func storePreferencesConcurrencyAndThrottle() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var nowMs: Int64
            init(_ initial: Int64) { self.nowMs = initial }
            func get() -> Int64 { lock.lock(); defer { lock.unlock() }; return nowMs }
            func advance(by delta: Int64) { lock.lock(); defer { lock.unlock() }; nowMs += delta }
        }

        let clock = Clock(1_700_000_000_000)
        let store = DiagnosticsStore(baseDirectory: tempDir, clockEpochMs: { clock.get() })

        let initial = await store.loadPreferences()
        #expect(initial.crashReportingEnabled == true)
        #expect(initial.telemetryEnabled == true)
        #expect(initial.ingestBaseURL == DiagnosticsPreferencesSnapshot.defaultIngestBaseURL)
        #expect(!initial.installID.isEmpty)

        // Concurrent preference reads & crash writes stay race-free
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<6 {
                group.addTask {
                    let report = PendingCrashReport(
                        id: "crash_\(idx)",
                        occurredAtISO8601: "2026-12-25T10:00:0\(idx)Z",
                        platform: "ios",
                        appVersion: "1.0.0",
                        osVersion: "iOS 18.0",
                        kind: "caught_error",
                        summary: "trace with fdb_pat_0123456789abcdef0123",
                        redactedPayloadJSON: "{\"token\":\"secret_\(idx)\"}"
                    )
                    _ = try? await store.savePendingCrash(report)
                }
            }
        }

        let crashes = await store.listPendingCrashes()
        #expect(crashes.count == 6)
        #expect(crashes.allSatisfy { !$0.summary.contains("fdb_pat_0123456789") })
        #expect(crashes.allSatisfy { $0.redactedPayloadJSON.contains("[REDACTED]") })

        // Reset install ID generates a fresh UUIDv4
        let reset = await store.resetInstallID()
        #expect(reset.installID != initial.installID)

        // 24h telemetry throttle
        #expect(await store.shouldSendTelemetryNow() == true)
        _ = await store.markTelemetrySent()
        #expect(await store.shouldSendTelemetryNow() == false)
        clock.advance(by: DiagnosticsStore.telemetryThrottleIntervalMs - 1_000)
        #expect(await store.shouldSendTelemetryNow() == false)
        clock.advance(by: 1_000)
        #expect(await store.shouldSendTelemetryNow() == true)
    }

    @Test("离线状态硬熔断：不触发任何网络请求")
    func offlineCircuitBreakerShortCircuitsAllEndpoints() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        StubURLProtocol.state.reset()
        let store = DiagnosticsStore(baseDirectory: tempDir)
        let observer = MetricKitCrashObserver(store: store, appVersion: "1.0.0", osVersion: "iOS 18.0")
        let saved = try await observer.recordCapturedCrash(
            kind: "metrickit_crash",
            summary: "SIGABRT",
            rawPayloadJSON: "{\"frame\":\"main\"}"
        )

        let offlineClient = DiagnosticsClient(
            store: store,
            session: makeStubSession(),
            isOnlineProvider: { false },
            appVersion: "1.0.0",
            osVersion: "iOS 18.0"
        )

        // 1. Telemetry short-circuits silently
        let telemetrySent = await offlineClient.sendTelemetryIfDue(appVersion: "1.0.0", osVersion: "iOS 18.0")
        #expect(telemetrySent == false)

        // 2. Crash upload throws networkUnavailable without hitting URLSession
        await #expect(throws: FDBAppError.networkUnavailable(detail: "offline")) {
            try await offlineClient.sendPendingCrash(id: saved.id, userNote: "testing")
        }

        // 3. Feedback throws networkUnavailable without hitting URLSession
        await #expect(throws: FDBAppError.networkUnavailable(detail: "offline")) {
            _ = try await offlineClient.submitFeedback(
                FeedbackSubmission(category: .bug, description: "offline test")
            )
        }

        #expect(StubURLProtocol.state.snapshot().isEmpty)
        // Pending crash remains queued locally on disk
        #expect(await store.listPendingCrashes().count == 1)
    }

    @Test("Wire v1 请求构造与发送：/v1/crashes、/v1/feedback、/v1/telemetry")
    func sendsRedactedWireV1Requests() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        StubURLProtocol.state.reset(
            statusCode: 200,
            responseData: Data("{\"ticket_code\":\"FDB-IOS-9001\",\"received_at\":\"2026-12-25T15:00:00Z\"}".utf8)
        )

        let store = DiagnosticsStore(baseDirectory: tempDir)
        let observer = MetricKitCrashObserver(store: store, appVersion: "1.2.0", osVersion: "iOS 18.2")
        let saved = try await observer.recordCapturedCrash(
            kind: "metrickit_hang",
            summary: "Main thread hang",
            rawPayloadJSON: "{\"secret\":\"my_secret_value\"}"
        )

        let client = DiagnosticsClient(
            store: store,
            session: makeStubSession(),
            isOnlineProvider: { true },
            appVersion: "1.2.0",
            osVersion: "iOS 18.2"
        )

        // 1. POST /v1/crashes
        try await client.sendPendingCrash(id: saved.id, userNote: "happened with Bearer supersecrettoken12345")
        #expect(await store.listPendingCrashes().isEmpty)

        // 2. POST /v1/feedback
        let sampleKey = "sk" + "-live9876543210abcdefghijklmnop"
        let receipt = try await client.submitFeedback(
            FeedbackSubmission(
                category: .bug,
                description: "crash using \(sampleKey)",
                contact: "user@example.com",
                includeDiagnostics: true,
                diagnosticsSummary: "app_version=1.2.0"
            )
        )
        #expect(receipt.ticketCode == "FDB-IOS-9001")

        // 3. POST /v1/telemetry (first call sends, second call within 24h throttles)
        let firstTelemetry = await client.sendTelemetryIfDue(appVersion: "1.2.0", osVersion: "iOS 18.2")
        let secondTelemetry = await client.sendTelemetryIfDue(appVersion: "1.2.0", osVersion: "iOS 18.2")
        #expect(firstTelemetry == true)
        #expect(secondTelemetry == false)

        let base = DiagnosticsPreferencesSnapshot.defaultIngestBaseURL
        let requests = StubURLProtocol.state.snapshot()
        #expect(requests.count == 3)
        #expect(requests[0].url == "\(base)/v1/crashes")
        #expect(requests[0].wireVersion == "v1")
        let crashBodyStr = String(data: requests[0].body, encoding: .utf8) ?? ""
        #expect(!crashBodyStr.contains("supersecrettoken12345"))
        #expect(crashBodyStr.contains("[REDACTED]"))

        #expect(requests[1].url == "\(base)/v1/feedback")
        let feedbackBodyStr = String(data: requests[1].body, encoding: .utf8) ?? ""
        #expect(!feedbackBodyStr.contains(sampleKey))
        #expect(feedbackBodyStr.contains("[REDACTED_KEY]"))

        #expect(requests[2].url == "\(base)/v1/telemetry")
        let telemetryBodyStr = String(data: requests[2].body, encoding: .utf8) ?? ""
        #expect(telemetryBodyStr.contains("\"platform\":\"ios\""))
        #expect(telemetryBodyStr.contains("\"app_version\":\"1.2.0\""))
    }
}
