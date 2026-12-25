import FDBCore
import FDBSecurity
import Foundation

/// Coordinates foreground/background lifecycle (`ScenePhase`) for ``URLSessionSSEClient``
/// so SSE streams suspend cleanly in background and resume with `Last-Event-ID` on foreground.
public actor SSELifecycleController {
    private var foreground: Bool
    private var foregroundWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var backgroundWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init(isForeground: Bool = true) {
        self.foreground = isForeground
    }

    public var isForeground: Bool {
        foreground
    }

    public func setForeground(_ isForeground: Bool) {
        guard foreground != isForeground else { return }
        foreground = isForeground
        if isForeground {
            let waiters = foregroundWaiters
            foregroundWaiters.removeAll()
            for continuation in waiters.values {
                continuation.resume()
            }
        } else {
            let waiters = backgroundWaiters
            backgroundWaiters.removeAll()
            for continuation in waiters.values {
                continuation.resume()
            }
        }
    }

    public func waitUntilForeground() async {
        if foreground { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if foreground {
                    continuation.resume()
                } else {
                    foregroundWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelForegroundWaiter(id: id) }
        }
    }

    public func waitUntilBackground() async {
        if !foreground { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !foreground {
                    continuation.resume()
                } else {
                    backgroundWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelBackgroundWaiter(id: id) }
        }
    }

    private func cancelForegroundWaiter(id: UUID) {
        if let continuation = foregroundWaiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }

    private func cancelBackgroundWaiter(id: UUID) {
        if let continuation = backgroundWaiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }
}

/// Computes reconnect backoff delay (in nanoseconds) for a 0-based retry `attempt`.
public protocol SSEReconnectBackoffProtocol: Sendable {
    func nextDelayNanoseconds(attempt: Int) -> UInt64
}

/// Full-jitter exponential backoff (`1s -> 2s -> 4s -> 8s -> max 30s`).
public struct FullJitterExponentialBackoff: SSEReconnectBackoffProtocol, Sendable {
    public typealias JitterProvider = @Sendable () -> Double

    private let initialDelayMs: UInt64
    private let maxDelayMs: UInt64
    private let jitterProvider: JitterProvider

    public init(
        initialDelayMs: UInt64 = 1_000,
        maxDelayMs: UInt64 = 30_000,
        jitterProvider: @escaping JitterProvider = { Double.random(in: 0.5...1.0) }
    ) {
        self.initialDelayMs = initialDelayMs
        self.maxDelayMs = maxDelayMs
        self.jitterProvider = jitterProvider
    }

    public func nextDelayNanoseconds(attempt: Int) -> UInt64 {
        let clampedAttempt = min(max(attempt, 0), 10)
        let multiplier = UInt64(1) << UInt64(clampedAttempt)
        let rawMs = min(maxDelayMs, initialDelayMs.multipliedReportingOverflow(by: multiplier).overflow ? maxDelayMs : initialDelayMs * multiplier)
        let jitter = min(max(jitterProvider(), 0.0), 1.0)
        let delayMs = max(UInt64(1), UInt64(Double(rawMs) * jitter))
        return delayMs * 1_000_000
    }
}

/// Pure RFC 8895 / WHATWG EventSource line-by-line SSE frame parser.
/// Handles multi-line `data:` joined by `\n`, `event:`, `id:`, `retry:`, ignores `:` comments,
/// and extracts numeric `seq` from `id` or JSON payload `{"seq": ...}`.
public struct SSELineParser: Sendable {
    public static let defaultEventType = "message"

    private var eventName: String = defaultEventType
    private var eventID: String?
    private var retryMs: Int64?
    private var dataLines: [String] = []
    private var hasFieldsInFrame = false

    public init() {}

    /// Feeds one decoded UTF-8 line (without trailing `\r`/`\n`). Returns a completed ``SSEFrame``
    /// whenever an empty delimiter line closes a non-empty frame.
    public mutating func feedLine(_ line: String) -> SSEFrame? {
        if line.isEmpty {
            return dispatchPendingFrame()
        }
        if line.hasPrefix(":") {
            // Comment / heartbeat ping
            return nil
        }

        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var afterColon = line[line.index(after: colonIndex)...]
            if afterColon.first == " " {
                afterColon = afterColon.dropFirst()
            }
            value = String(afterColon)
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            if !value.isEmpty {
                eventName = value
                hasFieldsInFrame = true
            }
        case "data":
            dataLines.append(value)
            hasFieldsInFrame = true
        case "id":
            if !value.contains("\0") {
                eventID = value
                hasFieldsInFrame = true
            }
        case "retry":
            if let parsed = Int64(value), parsed > 0 {
                retryMs = parsed
                hasFieldsInFrame = true
            }
        default:
            break
        }
        return nil
    }

    /// Flushes any trailing frame buffered at stream EOF (when server omits final blank line).
    public mutating func flushEOF() -> SSEFrame? {
        guard !dataLines.isEmpty else {
            resetFrame()
            return nil
        }
        return dispatchPendingFrame()
    }

    private mutating func dispatchPendingFrame() -> SSEFrame? {
        guard hasFieldsInFrame && (!dataLines.isEmpty || eventName != Self.defaultEventType || eventID != nil) else {
            resetFrame()
            return nil
        }
        let joinedData = dataLines.joined(separator: "\n")
        let seq = eventID.flatMap(Int64.init) ?? Self.extractSeqFromJSON(joinedData)
        let frame = SSEFrame(
            id: eventID,
            event: eventName,
            data: joinedData,
            retryMs: retryMs,
            seq: seq
        )
        resetFrame()
        return frame
    }

    private mutating func resetFrame() {
        eventName = Self.defaultEventType
        eventID = nil
        retryMs = nil
        dataLines.removeAll(keepingCapacity: true)
        hasFieldsInFrame = false
    }

    public static func extractSeqFromJSON(_ data: String) -> Int64? {
        let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let raw = trimmed.data(using: .utf8) else { return nil }
        guard let obj = try? JSONDecoder().decode([String: AnyJSONValue].self, from: raw) else { return nil }
        return obj["seq"]?.intValue
    }
}

/// Zero-dependency native `URLSession.bytes(for:)` SSE engine conforming to ``FDBSSEClientProtocol``.
public final class URLSessionSSEClient: FDBSSEClientProtocol, Sendable {
    public typealias SleepClosure = @Sendable (UInt64) async throws -> Void

    public static let eventAuthRevoked = "auth_revoked"
    public static let eventSessionRevoked = "session_revoked"
    public static let eventKillSwitch = "kill_switch"
    public static let eventShutdown = "shutdown"

    public static let terminalEvents: Set<String> = [
        eventAuthRevoked,
        eventSessionRevoked,
        eventKillSwitch,
        eventShutdown,
    ]

    public static let defaultBackgroundGraceNanoseconds: UInt64 = 15_000_000_000

    private let session: URLSession
    private let credentialVault: any CredentialVaultProtocol
    private let pinningDelegate: SPKIPinningDelegate?
    private let lifecycleController: SSELifecycleController
    private let backoff: any SSEReconnectBackoffProtocol
    private let sleep: SleepClosure
    private let backgroundGraceNanoseconds: UInt64
    private let userAgent: String
    private let logger: any SafeLoggerProtocol

    public init(
        session: URLSession? = nil,
        credentialVault: any CredentialVaultProtocol,
        pinningDelegate: SPKIPinningDelegate? = nil,
        lifecycleController: SSELifecycleController = SSELifecycleController(isForeground: true),
        backoff: any SSEReconnectBackoffProtocol = FullJitterExponentialBackoff(),
        sleep: @escaping SleepClosure = { try await Task.sleep(nanoseconds: $0) },
        backgroundGraceNanoseconds: UInt64 = URLSessionSSEClient.defaultBackgroundGraceNanoseconds,
        userAgent: String = URLSessionFDBAPIClient.defaultUserAgent,
        logger: any SafeLoggerProtocol = SafeLogger()
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 300
            config.timeoutIntervalForResource = 0
            self.session = URLSession(configuration: config, delegate: pinningDelegate, delegateQueue: nil)
        }
        self.credentialVault = credentialVault
        self.pinningDelegate = pinningDelegate
        self.lifecycleController = lifecycleController
        self.backoff = backoff
        self.sleep = sleep
        self.backgroundGraceNanoseconds = backgroundGraceNanoseconds
        self.userAgent = userAgent
        self.logger = logger
    }

    public func streamConversationEvents(
        endpoint: ServerEndpoint,
        conversationID: String,
        afterSeq: Int64?,
        runID: String?
    ) -> AsyncThrowingStream<SSEFrame, any Error> {
        let safeID: String
        do {
            safeID = try URLSessionFDBAPIClient.validateSinglePathSegment(conversationID, fieldName: "conversation_id")
        } catch {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }
        var extraQuery: [URLQueryItem] = []
        if let runID, !runID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            extraQuery.append(URLQueryItem(name: "run_id", value: runID))
        }
        return streamExtensionEvents(
            endpoint: endpoint,
            slug: FDBExtensionSlugs.workspaceHubChat,
            path: "conversations/\(safeID)/events",
            initialLastEventID: afterSeq.map(String.init),
            initialAfterSeq: afterSeq,
            extraQueryItems: extraQuery
        )
    }

    /// Streams SSE frames from a control-plane authenticated extension proxy route
    /// (`/api/v1/ext/routes/<slug>/<path>`), failing closed on invalid slugs/paths or
    /// HTTP 404/501 when the extension plugin is not installed.
    public func streamExtensionEvents(
        endpoint: ServerEndpoint,
        slug: String,
        path: String,
        initialLastEventID: String? = nil,
        initialAfterSeq: Int64? = nil,
        extraQueryItems: [URLQueryItem] = []
    ) -> AsyncThrowingStream<SSEFrame, any Error> {
        let pathSegments: [String]
        do {
            pathSegments = try URLSessionFDBAPIClient.resolveExtensionRouteSegments(slug: slug, path: path)
        } catch {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }
        return stream(
            endpoint: endpoint,
            pathSegments: pathSegments,
            initialLastEventID: initialLastEventID,
            initialAfterSeq: initialAfterSeq,
            extraQueryItems: extraQueryItems,
            extensionSlug: slug.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public func streamAuthEvents(
        endpoint: ServerEndpoint,
        lastEventID: String?
    ) -> AsyncThrowingStream<SSEFrame, any Error> {
        stream(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "auth", "events"],
            initialLastEventID: lastEventID,
            initialAfterSeq: lastEventID.flatMap(Int64.init),
            extraQueryItems: [],
            extensionSlug: nil
        )
    }

    public func stream(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        initialLastEventID: String? = nil,
        initialAfterSeq: Int64? = nil,
        extraQueryItems: [URLQueryItem] = [],
        extensionSlug: String? = nil
    ) -> AsyncThrowingStream<SSEFrame, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.runStreamLoop(
                    endpoint: endpoint,
                    pathSegments: pathSegments,
                    initialLastEventID: initialLastEventID,
                    initialAfterSeq: initialAfterSeq,
                    extraQueryItems: extraQueryItems,
                    extensionSlug: extensionSlug,
                    continuation: continuation
                )
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Internal Reconnect Loop

    private enum AttemptOutcome {
        case terminalEvent
        case authTerminated(Int)
        case pluginUnavailable(String, Int)
        case tlsFailure(FDBAppError)
        case backgroundSuspended(lastEventID: String?, lastSeq: Int64?)
        case disconnected(lastEventID: String?, lastSeq: Int64?, serverRetryMs: Int64?, receivedFrame: Bool)
    }

    private func runStreamLoop(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        initialLastEventID: String?,
        initialAfterSeq: Int64?,
        extraQueryItems: [URLQueryItem],
        extensionSlug: String?,
        continuation: AsyncThrowingStream<SSEFrame, any Error>.Continuation
    ) async {
        var lastEventID = initialLastEventID
        var lastSeq = initialAfterSeq
        var retryAttempt = 0

        while !Task.isCancelled {
            if await !lifecycleController.isForeground {
                await lifecycleController.waitUntilForeground()
                if Task.isCancelled { break }
                retryAttempt = 0
            }

            let outcome = await connectOnceWithLifecycle(
                endpoint: endpoint,
                pathSegments: pathSegments,
                extraQueryItems: extraQueryItems,
                lastEventID: lastEventID,
                lastSeq: lastSeq,
                extensionSlug: extensionSlug,
                continuation: continuation
            )

            if Task.isCancelled {
                break
            }

            switch outcome {
            case .terminalEvent:
                continuation.finish()
                return

            case let .authTerminated(status):
                continuation.yield(
                    SSEFrame(
                        id: lastEventID,
                        event: Self.eventAuthRevoked,
                        data: "{\"status\":\(status)}",
                        seq: lastSeq
                    )
                )
                continuation.finish()
                return

            case let .pluginUnavailable(slug, status):
                continuation.finish(
                    throwing: FDBAppError.pluginUnavailable(slug: slug, detail: "HTTP \(status)")
                )
                return

            case let .tlsFailure(appError):
                continuation.finish(throwing: appError)
                return

            case let .backgroundSuspended(updatedID, updatedSeq):
                lastEventID = updatedID
                lastSeq = updatedSeq
                retryAttempt = 0
                continue

            case let .disconnected(updatedID, updatedSeq, serverRetryMs, receivedFrame):
                lastEventID = updatedID
                lastSeq = updatedSeq
                if receivedFrame {
                    retryAttempt = 0
                }
                if await !lifecycleController.isForeground {
                    continue
                }
                let waitNs: UInt64
                if let serverRetryMs, serverRetryMs > 0 {
                    waitNs = UInt64(serverRetryMs) * 1_000_000
                } else {
                    waitNs = backoff.nextDelayNanoseconds(attempt: retryAttempt)
                }
                retryAttempt += 1
                do {
                    try await sleep(waitNs)
                } catch {
                    break
                }
            }
        }

        continuation.finish()
    }

    private func connectOnceWithLifecycle(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        extraQueryItems: [URLQueryItem],
        lastEventID: String?,
        lastSeq: Int64?,
        extensionSlug: String?,
        continuation: AsyncThrowingStream<SSEFrame, any Error>.Continuation
    ) async -> AttemptOutcome {
        let streamTask = Task<AttemptOutcome, Never> {
            await self.connectOnce(
                endpoint: endpoint,
                pathSegments: pathSegments,
                extraQueryItems: extraQueryItems,
                lastEventID: lastEventID,
                lastSeq: lastSeq,
                extensionSlug: extensionSlug,
                continuation: continuation
            )
        }

        let backgroundWatcher = Task<Bool, Never> {
            while !Task.isCancelled {
                await self.lifecycleController.waitUntilBackground()
                if Task.isCancelled { return false }
                do {
                    try await self.sleep(self.backgroundGraceNanoseconds)
                } catch {
                    return false
                }
                if await !self.lifecycleController.isForeground {
                    streamTask.cancel()
                    return true
                }
            }
            return false
        }

        let outcome = await streamTask.value
        backgroundWatcher.cancel()
        let suspended = await backgroundWatcher.value
        if suspended && !Task.isCancelled,
           case let .disconnected(updatedID, updatedSeq, _, _) = outcome {
            return .backgroundSuspended(lastEventID: updatedID, lastSeq: updatedSeq)
        }
        return outcome
    }

    private func connectOnce(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        extraQueryItems: [URLQueryItem],
        lastEventID: String?,
        lastSeq: Int64?,
        extensionSlug: String?,
        continuation: AsyncThrowingStream<SSEFrame, any Error>.Continuation
    ) async -> AttemptOutcome {
        var currentID = lastEventID
        var currentSeq = lastSeq
        var serverRetryMs: Int64?
        var receivedFrame = false

        guard let request = await buildSSERequest(
            endpoint: endpoint,
            pathSegments: pathSegments,
            extraQueryItems: extraQueryItems,
            lastEventID: currentID,
            lastSeq: currentSeq
        ) else {
            return .disconnected(lastEventID: currentID, lastSeq: currentSeq, serverRetryMs: nil, receivedFrame: false)
        }

        do {
            let (asyncBytes, response) = try await session.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return .disconnected(lastEventID: currentID, lastSeq: currentSeq, serverRetryMs: nil, receivedFrame: false)
            }

            let status = httpResponse.statusCode
            if status == 401 || status == 403 {
                return .authTerminated(status)
            }
            if let extensionSlug, status == 404 || status == 501 {
                return .pluginUnavailable(extensionSlug, status)
            }
            guard (200...299).contains(status) else {
                return .disconnected(lastEventID: currentID, lastSeq: currentSeq, serverRetryMs: nil, receivedFrame: false)
            }

            // Byte-level UTF-8 line reader preserving empty blank lines (SSE frame delimiters!).
            // Do NOT use `asyncBytes.lines` because Swift's AsyncLineSequence strips empty lines.
            var parser = SSELineParser()
            var lineBytes: [UInt8] = []
            lineBytes.reserveCapacity(256)

            for try await byte in asyncBytes {
                if Task.isCancelled {
                    return .disconnected(lastEventID: currentID, lastSeq: currentSeq, serverRetryMs: serverRetryMs, receivedFrame: receivedFrame)
                }
                if byte == 0x0A { // '\n'
                    if lineBytes.last == 0x0D { // strip '\r' in '\r\n'
                        lineBytes.removeLast()
                    }
                    let line = String(decoding: lineBytes, as: UTF8.self)
                    lineBytes.removeAll(keepingCapacity: true)

                    if let frame = parser.feedLine(line) {
                        receivedFrame = true
                        updateCursors(from: frame, lastEventID: &currentID, lastSeq: &currentSeq, serverRetryMs: &serverRetryMs)
                        continuation.yield(frame)
                        if Self.terminalEvents.contains(frame.event) {
                            return .terminalEvent
                        }
                    }
                } else {
                    lineBytes.append(byte)
                }
            }

            // Flush final unterminated line if any
            if !lineBytes.isEmpty {
                if lineBytes.last == 0x0D {
                    lineBytes.removeLast()
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                if let frame = parser.feedLine(line) {
                    receivedFrame = true
                    updateCursors(from: frame, lastEventID: &currentID, lastSeq: &currentSeq, serverRetryMs: &serverRetryMs)
                    continuation.yield(frame)
                    if Self.terminalEvents.contains(frame.event) {
                        return .terminalEvent
                    }
                }
            }

            if let trailing = parser.flushEOF() {
                receivedFrame = true
                updateCursors(from: trailing, lastEventID: &currentID, lastSeq: &currentSeq, serverRetryMs: &serverRetryMs)
                continuation.yield(trailing)
                if Self.terminalEvents.contains(trailing.event) {
                    return .terminalEvent
                }
            }

            return .disconnected(
                lastEventID: currentID,
                lastSeq: currentSeq,
                serverRetryMs: serverRetryMs,
                receivedFrame: receivedFrame
            )
        } catch is CancellationError {
            return .disconnected(lastEventID: currentID, lastSeq: currentSeq, serverRetryMs: serverRetryMs, receivedFrame: receivedFrame)
        } catch {
            let mapped = FDBNetworkErrorMapper.mapTransportError(
                error,
                host: request.url?.host,
                pinningDelegate: pinningDelegate
            )
            switch mapped {
            case .spkiPinMismatch, .tlsError:
                logger.log(.warning, category: "FDBNetworking", message: "SSE aborted fail-closed due to TLS/SPKI validation error")
                return .tlsFailure(mapped)
            default:
                logger.log(.debug, category: "FDBNetworking", message: "SSE connection closed; scheduling reconnect")
                return .disconnected(lastEventID: currentID, lastSeq: currentSeq, serverRetryMs: serverRetryMs, receivedFrame: receivedFrame)
            }
        }
    }

    private func updateCursors(
        from frame: SSEFrame,
        lastEventID: inout String?,
        lastSeq: inout Int64?,
        serverRetryMs: inout Int64?
    ) {
        if let id = frame.id, !id.isEmpty {
            lastEventID = id
        }
        if let seq = frame.seq ?? frame.id.flatMap(Int64.init) ?? SSELineParser.extractSeqFromJSON(frame.data) {
            lastSeq = seq
            if lastEventID == nil {
                lastEventID = String(seq)
            }
        }
        if let retry = frame.retryMs, retry > 0 {
            serverRetryMs = retry
        }
    }

    private func buildSSERequest(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        extraQueryItems: [URLQueryItem],
        lastEventID: String?,
        lastSeq: Int64?
    ) async -> URLRequest? {
        let trimmed = endpoint.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            return nil
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        let encoded = pathSegments.map {
            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? $0
        }
        components.percentEncodedPath = basePath + "/" + encoded.joined(separator: "/")

        var query = extraQueryItems
        if let lastSeq {
            query.append(URLQueryItem(name: "after_seq", value: String(lastSeq)))
        }
        if !query.isEmpty {
            components.queryItems = query
        }

        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        if let lastEventID, !lastEventID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
        }

        if let creds = try? await credentialVault.readCredentials(for: endpoint.serverID) {
            let bearerRaw = creds.bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bearer = (bearerRaw?.isEmpty == false) ? bearerRaw : nil
            let cookieRaw = creds.sessionCookie?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cookie = (cookieRaw?.isEmpty == false) ? cookieRaw : nil
            if let bearer {
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            } else if let cookie {
                let formatted = cookie.contains("=") ? cookie : "\(URLSessionFDBAPIClient.sessionCookieName)=\(cookie)"
                request.setValue(formatted, forHTTPHeaderField: "Cookie")
            }
        }

        return request
    }
}
