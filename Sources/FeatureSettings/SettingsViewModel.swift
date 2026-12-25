import FDBCore
import Foundation

@Observable
@MainActor
public final class SettingsViewModel {
    public var activeServer: ServerProfile?
    public var servers: [ServerProfile] = []
    public var themeMode: ThemeMode = .system
    public var sessions: [SessionInfo] = []
    public var serverVersion: String = ""
    public let appVersion: String
    public let apiVersion: String
    public var diagnosticSummary: String = ""

    public var isLoadingSessions: Bool = false
    public var isLoggingOut: Bool = false
    public var feedbackMessage: String?
    public var error: HumanError?

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let credentialVault: any CredentialVaultProtocol
    private let offlineCacheStore: any OfflineCacheStoreProtocol
    private let themePreferenceStore: any ThemePreferenceStoreProtocol
    private let onThemeModeChanged: (@MainActor (ThemeMode) -> Void)?
    private let onServerSwitched: (@MainActor (ServerProfile) -> Void)?
    private let onAddServerRequested: (@MainActor () -> Void)?
    private let onLoggedOut: (@MainActor () -> Void)?
    private let onSessionExpired: (@MainActor () -> Void)?

    public init(
        endpoint: ServerEndpoint,
        apiClient: any FDBAPIClientProtocol,
        credentialVault: any CredentialVaultProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        themePreferenceStore: any ThemePreferenceStoreProtocol,
        appVersion: String = "0.1.0",
        apiVersion: String = "v1",
        onThemeModeChanged: (@MainActor (ThemeMode) -> Void)? = nil,
        onServerSwitched: (@MainActor (ServerProfile) -> Void)? = nil,
        onAddServerRequested: (@MainActor () -> Void)? = nil,
        onLoggedOut: (@MainActor () -> Void)? = nil,
        onSessionExpired: (@MainActor () -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.apiClient = apiClient
        self.credentialVault = credentialVault
        self.offlineCacheStore = offlineCacheStore
        self.themePreferenceStore = themePreferenceStore
        self.appVersion = appVersion
        self.apiVersion = apiVersion
        self.onThemeModeChanged = onThemeModeChanged
        self.onServerSwitched = onServerSwitched
        self.onAddServerRequested = onAddServerRequested
        self.onLoggedOut = onLoggedOut
        self.onSessionExpired = onSessionExpired
    }

    public func load() async {
        isLoadingSessions = true
        error = nil

        themeMode = await themePreferenceStore.loadThemeMode()

        let storedServers = (try? await offlineCacheStore.listServerProfiles()) ?? []
        let active = (try? await offlineCacheStore.getActiveServerProfile())
            ?? storedServers.first { $0.id == endpoint.serverID }
            ?? ServerProfile(
                id: endpoint.serverID,
                name: endpoint.baseURL,
                baseURL: endpoint.baseURL,
                isActive: true
            )

        var resolvedVersion = active.serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if resolvedVersion.isEmpty {
            if let caps = try? await apiClient.fetchCapabilities(baseURL: endpoint.baseURL, ifNoneMatch: nil).value {
                resolvedVersion = caps.serverVersion
            }
        }

        activeServer = active
        servers = storedServers
        serverVersion = resolvedVersion
        diagnosticSummary = Self.buildDiagnosticSummary(
            appVersion: appVersion,
            serverVersion: resolvedVersion,
            apiVersion: apiVersion,
            serverID: endpoint.serverID,
            baseURL: endpoint.baseURL
        )

        do {
            let fetchedSessions = try await apiClient.listAuthSessions(endpoint: endpoint)
            sessions = fetchedSessions
            isLoadingSessions = false
            error = nil
        } catch {
            let presented = HumanError.present(anyError: error)
            isLoadingSessions = false
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func selectThemeMode(_ mode: ThemeMode) async {
        await themePreferenceStore.saveThemeMode(mode)
        themeMode = mode
        onThemeModeChanged?(mode)
    }

    public func switchServer(_ serverID: String) async {
        guard serverID != endpoint.serverID else { return }
        do {
            try await offlineCacheStore.setActiveServer(serverID: serverID)
            let updatedList = try await offlineCacheStore.listServerProfiles()
            servers = updatedList
            if let target = updatedList.first(where: { $0.id == serverID }) {
                activeServer = target
                onServerSwitched?(target)
            }
        } catch {
            self.error = HumanError.present(anyError: error)
        }
    }

    public func requestAddServer() {
        onAddServerRequested?()
    }

    public func revokeSession(_ sessionID: String) async {
        do {
            _ = try await apiClient.revokeAuthSession(endpoint: endpoint, sessionID: sessionID)
            sessions.removeAll { $0.id == sessionID }
            feedbackMessage = "已下线该登录设备"
            error = nil
        } catch {
            let presented = HumanError.present(anyError: error)
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func logout() async {
        guard !isLoggingOut else { return }
        isLoggingOut = true
        error = nil

        // Best-effort remote logout; always wipe local Keychain & per-server SQLite WAL cache cleanly.
        _ = try? await apiClient.logout(endpoint: endpoint)
        try? await credentialVault.clearServer(endpoint.serverID)
        try? await offlineCacheStore.clearServerCache(serverID: endpoint.serverID)
        try? await offlineCacheStore.removeServerProfile(serverID: endpoint.serverID)

        isLoggingOut = false
        onLoggedOut?()
    }

    public func clearError() {
        error = nil
    }

    public func clearFeedback() {
        feedbackMessage = nil
    }

    private static func buildDiagnosticSummary(
        appVersion: String,
        serverVersion: String,
        apiVersion: String,
        serverID: String,
        baseURL: String
    ) -> String {
        let resolvedServer = serverVersion.isEmpty ? "unknown" : serverVersion
        // l2-diagnostic
        return [
            "FDBase iOS Diagnostic",
            "app_version=\(appVersion)",
            "server_version=\(resolvedServer)",
            "api_version=\(apiVersion)",
            "server_id=\(serverID)",
            "server_origin=\(baseURL)",
        ].joined(separator: "\n")
    }
}
