import FDBCore
import Foundation

/// Concurrency-safe `actor` managing diagnostics preferences (`install_id`, toggles,
/// 24h telemetry throttle) and the atomic pending crash file queue with
/// `FileProtectionType.completeUntilFirstUserAuthentication`.
public actor DiagnosticsStore {
    public static let telemetryThrottleIntervalMs: Int64 = 24 * 60 * 60 * 1_000

    private let baseDirectory: URL
    private let crashesDirectory: URL
    private let preferencesFileURL: URL
    private let clockEpochMs: @Sendable () -> Int64
    private let uuidGenerator: @Sendable () -> String

    private var cachedPreferences: DiagnosticsPreferencesSnapshot?

    public init(
        baseDirectory: URL = DiagnosticsStore.defaultBaseDirectory(),
        clockEpochMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000.0) },
        uuidGenerator: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.baseDirectory = baseDirectory
        self.crashesDirectory = baseDirectory.appendingPathComponent("fdb_crashes", isDirectory: true)
        self.preferencesFileURL = baseDirectory.appendingPathComponent("diagnostics-preferences.json", isDirectory: false)
        self.clockEpochMs = clockEpochMs
        self.uuidGenerator = uuidGenerator
    }

    public static func defaultBaseDirectory() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return appSupport.appendingPathComponent("FDBaseDiagnostics", isDirectory: true)
    }

    // MARK: - Preferences

    public func loadPreferences() -> DiagnosticsPreferencesSnapshot {
        if let cachedPreferences {
            return cachedPreferences
        }
        if let data = try? Data(contentsOf: preferencesFileURL),
           let decoded = try? JSONDecoder().decode(DiagnosticsPreferencesSnapshot.self, from: data),
           !decoded.installID.isEmpty {
            cachedPreferences = decoded
            return decoded
        }
        let fresh = DiagnosticsPreferencesSnapshot(
            installID: uuidGenerator(),
            crashReportingEnabled: true,
            telemetryEnabled: true,
            ingestBaseURL: DiagnosticsPreferencesSnapshot.defaultIngestBaseURL,
            lastTelemetrySentAtEpochMs: nil
        )
        persistPreferences(fresh)
        cachedPreferences = fresh
        return fresh
    }

    public func setCrashReportingEnabled(_ enabled: Bool) -> DiagnosticsPreferencesSnapshot {
        let current = loadPreferences()
        let updated = DiagnosticsPreferencesSnapshot(
            installID: current.installID,
            crashReportingEnabled: enabled,
            telemetryEnabled: current.telemetryEnabled,
            ingestBaseURL: current.ingestBaseURL,
            lastTelemetrySentAtEpochMs: current.lastTelemetrySentAtEpochMs
        )
        persistPreferences(updated)
        cachedPreferences = updated
        return updated
    }

    public func setTelemetryEnabled(_ enabled: Bool) -> DiagnosticsPreferencesSnapshot {
        let current = loadPreferences()
        let updated = DiagnosticsPreferencesSnapshot(
            installID: current.installID,
            crashReportingEnabled: current.crashReportingEnabled,
            telemetryEnabled: enabled,
            ingestBaseURL: current.ingestBaseURL,
            lastTelemetrySentAtEpochMs: current.lastTelemetrySentAtEpochMs
        )
        persistPreferences(updated)
        cachedPreferences = updated
        return updated
    }

    public func setOnboardingConsent(enabled: Bool) -> DiagnosticsPreferencesSnapshot {
        let current = loadPreferences()
        let updated = DiagnosticsPreferencesSnapshot(
            installID: current.installID,
            crashReportingEnabled: enabled,
            telemetryEnabled: enabled,
            ingestBaseURL: current.ingestBaseURL,
            lastTelemetrySentAtEpochMs: current.lastTelemetrySentAtEpochMs
        )
        persistPreferences(updated)
        cachedPreferences = updated
        return updated
    }

    public func setIngestBaseURL(_ baseURL: String) -> DiagnosticsPreferencesSnapshot {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = loadPreferences()
        let updated = DiagnosticsPreferencesSnapshot(
            installID: current.installID,
            crashReportingEnabled: current.crashReportingEnabled,
            telemetryEnabled: current.telemetryEnabled,
            ingestBaseURL: trimmed.isEmpty ? DiagnosticsPreferencesSnapshot.defaultIngestBaseURL : trimmed,
            lastTelemetrySentAtEpochMs: current.lastTelemetrySentAtEpochMs
        )
        persistPreferences(updated)
        cachedPreferences = updated
        return updated
    }

    public func resetInstallID() -> DiagnosticsPreferencesSnapshot {
        let current = loadPreferences()
        let updated = DiagnosticsPreferencesSnapshot(
            installID: uuidGenerator(),
            crashReportingEnabled: current.crashReportingEnabled,
            telemetryEnabled: current.telemetryEnabled,
            ingestBaseURL: current.ingestBaseURL,
            lastTelemetrySentAtEpochMs: nil
        )
        persistPreferences(updated)
        cachedPreferences = updated
        return updated
    }

    // MARK: - 24h Telemetry Throttle

    public func shouldSendTelemetryNow() -> Bool {
        let prefs = loadPreferences()
        guard prefs.telemetryEnabled else { return false }
        guard let lastSent = prefs.lastTelemetrySentAtEpochMs else { return true }
        return (clockEpochMs() - lastSent) >= Self.telemetryThrottleIntervalMs
    }

    public func markTelemetrySent() -> DiagnosticsPreferencesSnapshot {
        let current = loadPreferences()
        let updated = DiagnosticsPreferencesSnapshot(
            installID: current.installID,
            crashReportingEnabled: current.crashReportingEnabled,
            telemetryEnabled: current.telemetryEnabled,
            ingestBaseURL: current.ingestBaseURL,
            lastTelemetrySentAtEpochMs: clockEpochMs()
        )
        persistPreferences(updated)
        cachedPreferences = updated
        return updated
    }

    // MARK: - Pending Crash Queue (Atomic Write + CompleteUntilFirstUserAuthentication)

    @discardableResult
    public func savePendingCrash(_ report: PendingCrashReport) throws -> PendingCrashReport {
        try ensureDirectory(crashesDirectory)
        let sanitizedReport = PendingCrashReport(
            id: sanitizeFileComponent(report.id),
            occurredAtISO8601: report.occurredAtISO8601,
            platform: report.platform,
            appVersion: report.appVersion,
            osVersion: report.osVersion,
            kind: DiagnosticsRedactor.redact(report.kind),
            summary: DiagnosticsRedactor.redact(report.summary),
            redactedPayloadJSON: DiagnosticsRedactor.redact(report.redactedPayloadJSON)
        )
        let targetURL = crashFileURL(for: sanitizedReport.id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(sanitizedReport)
        try writeProtectedAtomically(data: data, to: targetURL)
        return sanitizedReport
    }

    public func listPendingCrashes() -> [PendingCrashReport] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: crashesDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        var reports: [PendingCrashReport] = []
        for url in urls where url.lastPathComponent.hasPrefix("pending-") && url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let report = try? decoder.decode(PendingCrashReport.self, from: data) {
                reports.append(report)
            }
        }
        return reports.sorted { $0.occurredAtISO8601 > $1.occurredAtISO8601 }
    }

    public func readPendingCrash(id: String) -> PendingCrashReport? {
        let url = crashFileURL(for: sanitizeFileComponent(id))
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PendingCrashReport.self, from: data)
    }

    public func removePendingCrash(id: String) {
        let url = crashFileURL(for: sanitizeFileComponent(id))
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Private Helpers

    private func crashFileURL(for sanitizedID: String) -> URL {
        crashesDirectory.appendingPathComponent("pending-\(sanitizedID).json", isDirectory: false)
    }

    private func sanitizeFileComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars
            .filter { allowed.contains($0) }
            .map { String($0) }
            .joined()
        return cleaned.isEmpty ? uuidGenerator() : cleaned
    }

    private func persistPreferences(_ snapshot: DiagnosticsPreferencesSnapshot) {
        try? ensureDirectory(baseDirectory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? writeProtectedAtomically(data: data, to: preferencesFileURL)
    }

    private func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func writeProtectedAtomically(data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }
}
