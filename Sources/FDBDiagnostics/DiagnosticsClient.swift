import FDBCore
import Foundation

/// Native `URLSession`-backed L2 Wire v1 diagnostics, feedback, and transparent telemetry client
/// with a hard offline circuit-breaker (`ADR-0009`).
public final class DiagnosticsClient: DiagnosticsServiceProtocol, Sendable {
    private let store: DiagnosticsStore
    private let session: URLSession
    private let isOnlineProvider: @Sendable () -> Bool
    private let appVersion: String
    private let osVersion: String
    private let clockDate: @Sendable () -> Date

    public init(
        store: DiagnosticsStore,
        session: URLSession = .shared,
        isOnlineProvider: @escaping @Sendable () -> Bool = { true },
        appVersion: String = "0.1.0",
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        clockDate: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.session = session
        self.isOnlineProvider = isOnlineProvider
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.clockDate = clockDate
    }

    public func loadPreferences() async -> DiagnosticsPreferencesSnapshot {
        await store.loadPreferences()
    }

    public func setCrashReportingEnabled(_ enabled: Bool) async -> DiagnosticsPreferencesSnapshot {
        await store.setCrashReportingEnabled(enabled)
    }

    public func setTelemetryEnabled(_ enabled: Bool) async -> DiagnosticsPreferencesSnapshot {
        await store.setTelemetryEnabled(enabled)
    }

    public func setOnboardingConsent(enabled: Bool) async -> DiagnosticsPreferencesSnapshot {
        await store.setOnboardingConsent(enabled: enabled)
    }

    public func resetInstallID() async -> DiagnosticsPreferencesSnapshot {
        await store.resetInstallID()
    }

    public func listPendingCrashes() async -> [PendingCrashReport] {
        await store.listPendingCrashes()
    }

    public func discardPendingCrash(id: String) async {
        await store.removePendingCrash(id: id)
    }

    public func sendPendingCrash(id: String, userNote: String?) async throws {
        guard isOnlineProvider() else {
            throw FDBAppError.networkUnavailable(detail: "offline")
        }
        guard let report = await store.readPendingCrash(id: id) else {
            return
        }
        let prefs = await store.loadPreferences()
        let cleanedNote = userNote?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
            .map(DiagnosticsRedactor.redact)

        let wirePayload = DiagnosticsWireCrashPayload(
            installID: prefs.installID,
            reportID: report.id,
            platform: report.platform,
            appVersion: report.appVersion,
            osVersion: report.osVersion,
            kind: report.kind,
            occurredAt: report.occurredAtISO8601,
            summary: DiagnosticsRedactor.redact(report.summary),
            payloadJSON: DiagnosticsRedactor.redact(report.redactedPayloadJSON),
            userNote: cleanedNote
        )

        let request = try buildWireRequest(
            baseURL: prefs.ingestBaseURL,
            path: "/v1/crashes",
            body: wirePayload
        )
        _ = try await performRequest(request)
        await store.removePendingCrash(id: id)
    }

    public func submitFeedback(_ submission: FeedbackSubmission) async throws -> FeedbackTicketReceipt {
        guard isOnlineProvider() else {
            throw FDBAppError.networkUnavailable(detail: "offline")
        }
        let trimmedDescription = submission.description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDescription.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    detail: "请填写问题描述",
                    errors: [FieldValidationError(location: "body.content", message: "required")]
                )
            )
        }

        let prefs = await store.loadPreferences()
        let wirePayload = DiagnosticsWireFeedbackPayload(
            installID: prefs.installID,
            platform: "ios",
            appVersion: appVersion,
            osVersion: DiagnosticsRedactor.redact(osVersion),
            category: submission.category.rawValue,
            description: DiagnosticsRedactor.redact(trimmedDescription),
            contact: submission.contact?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nonEmpty
                .map(DiagnosticsRedactor.redact),
            diagnosticsSummary: submission.includeDiagnostics
                ? submission.diagnosticsSummary?.nonEmpty.map(DiagnosticsRedactor.redact)
                : nil
        )

        let request = try buildWireRequest(
            baseURL: prefs.ingestBaseURL,
            path: "/v1/feedback",
            body: wirePayload
        )
        let data = try await performRequest(request)
        if let receipt = try? JSONDecoder().decode(FeedbackTicketReceipt.self, from: data),
           !receipt.ticketCode.isEmpty {
            return receipt
        }
        return FeedbackTicketReceipt(ticketCode: "FDB-\(UUID().uuidString.prefix(8).uppercased())")
    }

    public func sendTelemetryIfDue(appVersion: String, osVersion: String) async -> Bool {
        guard isOnlineProvider() else {
            return false
        }
        guard await store.shouldSendTelemetryNow() else {
            return false
        }
        let prefs = await store.loadPreferences()
        guard prefs.telemetryEnabled else {
            return false
        }

        let formatter = ISO8601DateFormatter()
        let wirePayload = DiagnosticsWireTelemetryPayload(
            installID: prefs.installID,
            platform: "ios",
            appVersion: appVersion,
            osVersion: DiagnosticsRedactor.redact(osVersion),
            sentAt: formatter.string(from: clockDate())
        )

        guard let request = try? buildWireRequest(
            baseURL: prefs.ingestBaseURL,
            path: "/v1/telemetry",
            body: wirePayload
        ) else {
            return false
        }

        do {
            _ = try await performRequest(request)
            _ = await store.markTelemetrySent()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Wire v1 Request Builder

    public func buildWireRequest<Body: Encodable>(
        baseURL: String,
        path: String,
        body: Body
    ) throws -> URLRequest {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(trimmedBase)\(path)") else {
            throw FDBAppError.unexpected(typeName: "InvalidURL", detail: path)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("v1", forHTTPHeaderField: "X-FDB-Wire-Version")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try encoder.encode(body)
        return request
    }

    private func performRequest(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FDBAppError.networkUnavailable(detail: "non_http_response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw FDBAppError.httpStatus(http.statusCode, rawBody: nil)
        }
        return data
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
