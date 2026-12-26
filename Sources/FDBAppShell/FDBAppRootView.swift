import FDBCore
import FDBDiagnostics
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FDBSystemIntegrations
import FeatureApprovals
import FeatureCalendar
import FeatureChat
import FeatureHub
import FeatureKB
import FeatureOnboarding
import FeatureOntology
import FeatureSettings
import FeatureSpaces
import FeatureTables
import Network
import SwiftUI
import ToneIR
import ToneUI
#if canImport(SafariServices) && os(iOS)
import SafariServices
import UIKit
#endif

public enum FDBMainTab: String, Sendable, CaseIterable, Hashable {
    case hub
    case approvals
    case spaces
    case settings

    public var title: String {
        switch self {
        case .hub: return "指挥中心"
        case .approvals: return "审批"
        case .spaces: return "空间"
        case .settings: return "设置"
        }
    }

    public var systemImage: String {
        switch self {
        case .hub: return "square.grid.2x2"
        case .approvals: return "checkmark.square"
        case .spaces: return "folder"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// Space-scoped file deep-link destination (`fdb://<space>/vfs/file/<path>`).
public struct DeepLinkedSpaceFileTarget: Sendable, Equatable, Hashable {
    public let slug: String
    public let path: String

    public init(slug: String, path: String) {
        self.slug = slug
        self.path = path
    }
}

/// Identifiable validated HTTPS URL presented inside an isolated in-app `SFSafariViewController`.
public struct PresentedExternalURL: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { url.absoluteString }
    public let url: URL

    public init(url: URL) {
        self.url = url
    }
}

private struct OutboxChatDraftPayload: Codable, Sendable {
    let conversationID: String
    let content: String

    enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case content
    }
}

/// Active M2 expanded workspace module destination routed via canonical `fdb://` deep links.
public enum FDBWorkspaceModuleDestination: Sendable, Equatable, Hashable, Identifiable {
    case kb(spaceSlug: String? = nil, path: String? = nil)
    case tables(spaceSlug: String? = nil, tableID: String? = nil)
    case calendar(eventID: String? = nil)
    case ontology(spaceSlug: String? = nil, namespace: String? = nil, objectType: String? = nil, objectID: String? = nil)

    public var id: String {
        switch self {
        case let .kb(spaceSlug, path):
            return "kb::\(spaceSlug ?? "")::\(path ?? "")"
        case let .tables(spaceSlug, tableID):
            return "tables::\(spaceSlug ?? "")::\(tableID ?? "")"
        case let .calendar(eventID):
            return "calendar::\(eventID ?? "")"
        case let .ontology(spaceSlug, namespace, objectType, objectID):
            return "ontology::\(spaceSlug ?? "")::\(namespace ?? "")::\(objectType ?? "")::\(objectID ?? "")"
        }
    }
}

/// Composition root router & lifecycle coordinator for `FDBAppShell`.
@Observable
@MainActor
public final class FDBAppShellRouter {
    public var activeDeepLink: FDBDeepLink?
    public var pendingDeepLink: FDBDeepLink?
    public var isRestoringSession: Bool = true
    public var activeServer: ServerProfile?
    public var isAddingServer: Bool = false
    public var selectedTab: FDBMainTab = .hub
    public var activeChatConversationID: String?
    public var activeWorkspaceModule: FDBWorkspaceModuleDestination?
    public var deepLinkedApprovalID: String?
    public var deepLinkedSpaceSlug: String?
    public var deepLinkedSpaceFile: DeepLinkedSpaceFileTarget?
    public var spacesSearchFocusTrigger: Int = 0
    public var brandConfig: BrandConfig?
    public var themeMode: ThemeMode = .system
    public var orgMode: String?
    public var pendingApprovalsCount: Int = 0
    public var allowedEntryOrigins: [String] = []
    public var activeVersionSkew: VersionSkewState?
    public var skewWarningDismissed: Bool = false
    public var mustChangePasswordRequired: Bool = false
    public var workspaceMeetingsAvailable: Bool = false
    public var presentedExternalURL: PresentedExternalURL?
    public var pendingCrashReport: PendingCrashReport?
    public var isSendingCrashReport: Bool = false
    public var crashRecoveryError: HumanError?
    public var pendingVoiceStartRequest: Bool = false
    public var pendingQuickAskPrompt: String?
    public var isCommandPalettePresented: Bool = false
    public var commandPaletteQuery: String = ""
    public var commandPaletteResults: [CommandPaletteEntry] = CommandPaletteEntry.defaultQuickActions
    public var foregroundRefreshTrigger: Int = 0

    private var snoozedCrashReportIDs: Set<String> = []
    private var isSceneActive: Bool = true
    private var isReplayingOutbox: Bool = false
    private var pendingReplayPassRequested: Bool = false
    private var lastAuthEventID: String?
    private var authEventStreamServerID: String?
    private var authEventsTask: Task<Void, Never>?
    private var workspaceBootstrapTask: Task<Void, Never>?
    private var workspaceGeneration: UInt64 = 0
    private var endingServerID: String?
    private var pathMonitor: NWPathMonitor?
    private var wasNetworkSatisfied: Bool = true

    public var isPersonalMode: Bool {
        orgMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "opc"
    }

    /// Suppresses the Approvals tab in personal (`opc`) mode when there are zero pending
    /// approvals; automatically surfaces it as soon as pending approvals arrive or the
    /// organization upgrades to enterprise mode.
    public var shouldShowApprovalsTab: Bool {
        !(isPersonalMode && pendingApprovalsCount <= 0)
    }

    public var visibleTabs: [FDBMainTab] {
        FDBMainTab.allCases.filter { tab in
            if tab == .approvals {
                return shouldShowApprovalsTab
            }
            return true
        }
    }

    public var isHardBlockedByVersionSkew: Bool {
        if case .hardBlock = activeVersionSkew {
            return true
        }
        return false
    }

    public func updateOrgMode(_ mode: String?) {
        orgMode = mode
        if !shouldShowApprovalsTab && selectedTab == .approvals {
            selectedTab = .hub
        }
    }

    public func updatePendingApprovalsCount(_ count: Int) {
        pendingApprovalsCount = max(0, count)
        if !shouldShowApprovalsTab && selectedTab == .approvals {
            selectedTab = .hub
        }
    }

    public init(
        activeDeepLink: FDBDeepLink? = nil,
        themeStore: (any ThemePreferenceStoreProtocol)? = nil
    ) {
        self.activeDeepLink = activeDeepLink
        if let themeStore {
            self.themeMode = themeStore.loadThemeModeSync()
            self.brandConfig = themeStore.loadCachedBrandSync(for: nil)
        }
    }

    /// Creates a Frame-1 Zero-FOUC router pre-populated with saved `ThemeMode` and cached `BrandConfig`.
    public static func bootstrapped(
        activeDeepLink: FDBDeepLink? = nil,
        themeStore: any ThemePreferenceStoreProtocol = UserDefaultsThemePreferenceStore()
    ) -> FDBAppShellRouter {
        FDBAppShellRouter(activeDeepLink: activeDeepLink, themeStore: themeStore)
    }

    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        guard let route = FDBSystemDeepLinkBridge.parseSystemURI(url.absoluteString) else {
            return false
        }
        switch route {
        case .startVoiceCapture:
            pendingVoiceStartRequest = true
            return true
        case let .deepLink(link, prompt):
            if let prompt {
                pendingQuickAskPrompt = prompt
            }
            activeDeepLink = link
            return true
        }
    }

    /// Consumes a live ``FDBSystemRoute`` dispatched by Siri, Action Button, Shortcuts, or deep links.
    public func consumeSystemRoute(
        _ route: FDBSystemRoute,
        onboardingViewModel: OnboardingViewModel
    ) async {
        switch route {
        case .startVoiceCapture:
            pendingVoiceStartRequest = true
        case let .deepLink(link, prompt):
            if let prompt {
                pendingQuickAskPrompt = prompt
            }
            await consumeDeepLink(link, onboardingViewModel: onboardingViewModel)
        }
    }

    /// Resolves and routes a CoreSpotlight `NSUserActivity` continuation back to its owning workspace & deep link.
    @discardableResult
    public func handleIncomingUserActivity(
        _ activity: NSUserActivity,
        onboardingViewModel: OnboardingViewModel? = nil,
        using container: AppContainer? = nil
    ) async -> Bool {
        guard let selection = FDBSpotlightCodec.resolveSelection(from: activity) else {
            return false
        }
        if let targetServerID = selection.serverID,
           let container,
           activeServer?.id != targetServerID {
            let profiles = (try? await container.offlineCacheStore.listServerProfiles()) ?? []
            if let targetProfile = profiles.first(where: { $0.id == targetServerID }) {
                await container.hydrateSPKIPins(for: targetProfile.id, baseURL: targetProfile.baseURL)
                let creds = try? await container.credentialVault.readCredentials(for: targetProfile.id)
                if creds?.hasAuthSecret == true {
                    try? await container.offlineCacheStore.setActiveServer(serverID: targetProfile.id)
                    await handleServerSwitched(targetProfile, using: container)
                }
            }
        }
        if let onboardingViewModel {
            await consumeDeepLink(selection.deepLink, onboardingViewModel: onboardingViewModel)
        } else {
            activeDeepLink = selection.deepLink
        }
        return true
    }

    public func restoreSession(using container: AppContainer) async {
        await container.seedHermeticFixtureIfNeeded()

        // Synchronously apply cached appearance before awaiting disk/Keychain I/O
        themeMode = container.themePreferenceStore.loadThemeModeSync()
        if brandConfig == nil {
            brandConfig = container.themePreferenceStore.loadCachedBrandSync(for: nil)
        }
        themeMode = await container.themePreferenceStore.loadThemeMode()

        let storedActive = try? await container.offlineCacheStore.getActiveServerProfile()
        let allProfiles = (try? await container.offlineCacheStore.listServerProfiles()) ?? []

        var orderedCandidates: [ServerProfile] = []
        if let storedActive {
            orderedCandidates.append(storedActive)
        }
        for profile in allProfiles where !orderedCandidates.contains(where: { $0.id == profile.id }) {
            orderedCandidates.append(profile)
        }

        var restoredServer: ServerProfile?
        for candidate in orderedCandidates {
            await container.hydrateSPKIPins(for: candidate.id, baseURL: candidate.baseURL)
            let creds = try? await container.credentialVault.readCredentials(for: candidate.id)
            if creds?.hasAuthSecret == true {
                restoredServer = candidate
                break
            }
        }

        if let server = restoredServer {
            if storedActive?.id != server.id {
                try? await container.offlineCacheStore.setActiveServer(serverID: server.id)
            }
            activeServer = server
            let cachedBrand = (try? await container.offlineCacheStore.readBrand(for: server.id))
                ?? container.themePreferenceStore.loadCachedBrandSync(for: server.id)
            brandConfig = cachedBrand
            if let cachedBrand {
                container.themePreferenceStore.saveCachedBrandSync(cachedBrand, for: server.id)
            }
            if container.isHermeticUITest {
                orgMode = HermeticUITestFixture.demoOrg.mode
                pendingApprovalsCount = 1
                workspaceMeetingsAvailable = true
            }
        } else {
            activeServer = nil
            brandConfig = nil
        }

        let pendingCrashes = await container.diagnosticsService.listPendingCrashes()
        pendingCrashReport = pendingCrashes.first { !snoozedCrashReportIDs.contains($0.id) }
        isRestoringSession = false

        // P0-5 Privacy Gate: NEVER fire telemetry before user completes Onboarding & records consent.
        if let server = activeServer {
            startWorkspaceBackgroundMonitors(for: server, using: container)
            let diagnostics = container.diagnosticsService
            let version = container.clientVersion
            let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
            Task {
                let prefs = await diagnostics.loadPreferences()
                guard prefs.telemetryEnabled else { return }
                _ = await diagnostics.sendTelemetryIfDue(appVersion: version, osVersion: osVersion)
            }
            scheduleWorkspaceBootstrapAndReplay(for: server.id, using: container)
        } else {
            stopWorkspaceBackgroundMonitors()
        }
    }

    public func sendPendingCrash(userNote: String?, using container: AppContainer) async {
        guard let report = pendingCrashReport, !isSendingCrashReport else { return }
        isSendingCrashReport = true
        crashRecoveryError = nil
        do {
            try await container.diagnosticsService.sendPendingCrash(id: report.id, userNote: userNote)
            snoozedCrashReportIDs.remove(report.id)
            isSendingCrashReport = false
            let remaining = await container.diagnosticsService.listPendingCrashes()
            pendingCrashReport = remaining.first { !snoozedCrashReportIDs.contains($0.id) }
        } catch {
            isSendingCrashReport = false
            crashRecoveryError = HumanError.present(anyError: error)
        }
    }

    /// Explicitly discards and deletes the pending crash report from disk (invoked ONLY by the「忽略」CTA).
    public func discardPendingCrash(using container: AppContainer) async {
        guard let report = pendingCrashReport else { return }
        snoozedCrashReportIDs.remove(report.id)
        await container.diagnosticsService.discardPendingCrash(id: report.id)
        crashRecoveryError = nil
        let remaining = await container.diagnosticsService.listPendingCrashes()
        pendingCrashReport = remaining.first { !snoozedCrashReportIDs.contains($0.id) }
    }

    /// Snoozes the crash recovery sheet for the current app session when dismissed via swipe-down,
    /// keeping the report safely on disk for future opt-in submission.
    public func snoozePendingCrashSheet() {
        guard let report = pendingCrashReport else { return }
        snoozedCrashReportIDs.insert(report.id)
        crashRecoveryError = nil
        pendingCrashReport = nil
    }

    public func beginAddingServer(
        onboardingViewModel: OnboardingViewModel? = nil,
        using container: AppContainer? = nil
    ) async {
        if let current = activeServer, let container {
            await container.abortActiveVoiceCapture(for: current.id, reason: "adding_server")
        }
        if let onboardingViewModel {
            Self.resetOnboardingState(onboardingViewModel)
        }
        isAddingServer = true
    }

    public func handleAuthenticated(_ profile: ServerProfile) {
        activeServer = profile
        brandConfig = nil
        orgMode = nil
        pendingApprovalsCount = 0
        allowedEntryOrigins = []
        activeVersionSkew = nil
        skewWarningDismissed = false
        mustChangePasswordRequired = false
        workspaceMeetingsAvailable = false
        isAddingServer = false
        activeChatConversationID = nil
        activeWorkspaceModule = nil
        deepLinkedApprovalID = nil
        deepLinkedSpaceSlug = nil
        deepLinkedSpaceFile = nil
        selectedTab = .hub
    }

    public func completeAuthentication(
        _ profile: ServerProfile,
        previousServerID: String?,
        onboardingViewModel: OnboardingViewModel,
        using container: AppContainer
    ) async {
        if let previousServerID, previousServerID != profile.id {
            await container.abortActiveVoiceCapture(for: previousServerID, reason: "authenticated_new_server")
        }
        Self.resetOnboardingState(onboardingViewModel)
        handleAuthenticated(profile)
        await container.hydrateSPKIPins(for: profile.id, baseURL: profile.baseURL)
        brandConfig = (try? await container.offlineCacheStore.readBrand(for: profile.id))
            ?? container.themePreferenceStore.loadCachedBrandSync(for: profile.id)
        startWorkspaceBackgroundMonitors(for: profile, using: container)

        if let queuedLink = pendingDeepLink {
            pendingDeepLink = nil
            await consumeDeepLink(queuedLink, onboardingViewModel: onboardingViewModel)
        }

        scheduleWorkspaceBootstrapAndReplay(for: profile.id, using: container)
    }

    public func handleServerSwitched(_ server: ServerProfile, using container: AppContainer) async {
        workspaceGeneration &+= 1
        workspaceBootstrapTask?.cancel()
        workspaceBootstrapTask = nil
        if let previous = activeServer, previous.id != server.id {
            await container.abortActiveVoiceCapture(for: previous.id, reason: "server_switched")
        }
        await container.hydrateSPKIPins(for: server.id, baseURL: server.baseURL)
        let cachedBrand = (try? await container.offlineCacheStore.readBrand(for: server.id))
            ?? container.themePreferenceStore.loadCachedBrandSync(for: server.id)
        brandConfig = cachedBrand
        if let cachedBrand {
            container.themePreferenceStore.saveCachedBrandSync(cachedBrand, for: server.id)
        }
        orgMode = nil
        pendingApprovalsCount = 0
        allowedEntryOrigins = []
        activeVersionSkew = nil
        skewWarningDismissed = false
        mustChangePasswordRequired = false
        workspaceMeetingsAvailable = false
        activeChatConversationID = nil
        activeWorkspaceModule = nil
        deepLinkedApprovalID = nil
        deepLinkedSpaceSlug = nil
        deepLinkedSpaceFile = nil
        activeServer = server
        selectedTab = .hub
        startWorkspaceBackgroundMonitors(for: server, using: container)
        scheduleWorkspaceBootstrapAndReplay(for: server.id, using: container)
    }

    /// Clears revoked auth secrets (preserving SPKI pins if present) BEFORE selecting any
    /// remaining valid server or falling back cleanly to Onboarding.
    public func handleSessionExpired(using container: AppContainer) async {
        guard let endedServer = activeServer, endingServerID != endedServer.id else { return }
        endingServerID = endedServer.id
        defer {
            if endingServerID == endedServer.id {
                endingServerID = nil
            }
        }
        workspaceGeneration &+= 1
        workspaceBootstrapTask?.cancel()
        workspaceBootstrapTask = nil

        // Wipe revoked auth secrets immediately (preserving SPKI pins) before slower system cleanups.
        if let keychain = container.credentialVault as? KeychainStore {
            try? await keychain.clearServer(endedServer.id)
        } else if let existing = try? await container.credentialVault.readCredentials(for: endedServer.id),
                  !existing.spkiPins.isEmpty {
            try? await container.credentialVault.saveCredentials(
                ServerCredentials(
                    bearerToken: nil,
                    sessionCookie: nil,
                    refreshHint: nil,
                    sessionID: nil,
                    tokenExpiresAt: nil,
                    spkiPins: existing.spkiPins
                ),
                for: endedServer.id
            )
        } else {
            try? await container.credentialVault.clearServer(endedServer.id)
        }

        await container.abortAndPurgeVoiceCapture(for: endedServer.id, reason: "session_expired")
        try? await container.spotlightIndexer.purgeServer(serverID: endedServer.id)
        await container.liveActivityController.endAllActivities(forServerID: endedServer.id)

        await transitionAfterServerEnded(endedServer, clearInMemorySPKIPins: false, using: container)
    }

    /// Full user-initiated logout: clears stored auth secrets, trust pins, Spotlight domain, Live Activities,
    /// SQLite cache & ServerProfile (idempotent when invoked after `SettingsViewModel.logout()`, and
    /// self-sufficient when invoked directly from `VersionHardBlockView`), and transitions to Onboarding.
    public func handleLoggedOut(using container: AppContainer) async {
        guard let endedServer = activeServer, endingServerID != endedServer.id else { return }
        endingServerID = endedServer.id
        defer {
            if endingServerID == endedServer.id {
                endingServerID = nil
            }
        }
        workspaceGeneration &+= 1
        workspaceBootstrapTask?.cancel()
        workspaceBootstrapTask = nil
        await container.abortAndPurgeVoiceCapture(for: endedServer.id, reason: "logout")
        try? await container.spotlightIndexer.purgeServer(serverID: endedServer.id)
        await container.liveActivityController.endAllActivities(forServerID: endedServer.id)
        container.themePreferenceStore.saveCachedBrandSync(nil, for: endedServer.id)
        await container.deleteServerCredentialsCompletely(for: endedServer.id)
        try? await container.offlineCacheStore.clearServerCache(serverID: endedServer.id)
        try? await container.offlineCacheStore.removeServerProfile(serverID: endedServer.id)
        await transitionAfterServerEnded(endedServer, clearInMemorySPKIPins: true, using: container)
    }

    public func consumeDeepLink(
        _ link: FDBDeepLink,
        onboardingViewModel: OnboardingViewModel
    ) async {
        switch link {
        case let .pair(origin, code, spki):
            if activeServer != nil {
                isAddingServer = true
            }
            await onboardingViewModel.handlePairDeepLink(origin: origin, code: code, spki: spki)

        case .authCallback:
            // Guard `fdb://auth/callback` strictly behind an active pending OIDC session;
            // unsolicited auth callbacks are ignored silently for anti-CSRF safety.
            guard onboardingViewModel.hasPendingOIDCSession else {
                return
            }
            if activeServer != nil {
                isAddingServer = true
            }

        case .hub:
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedApprovalID = nil
            deepLinkedSpaceSlug = nil
            deepLinkedSpaceFile = nil
            selectedTab = .hub

        case let .chat(conversationID):
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeWorkspaceModule = nil
            if let validConvID = Self.nonBlank(conversationID) {
                activeChatConversationID = validConvID
            } else {
                // Bare `fdb://chat` has no conversation ID; open Hub conversation list rather than a 404 "default" ID.
                activeChatConversationID = nil
                selectedTab = .hub
            }

        case .approvals:
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedApprovalID = nil
            selectedTab = .approvals

        case let .approvalDetail(approvalID):
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedApprovalID = approvalID
            if !shouldShowApprovalsTab {
                pendingApprovalsCount = max(1, pendingApprovalsCount)
            }
            selectedTab = .approvals

        case .spaces:
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedSpaceSlug = nil
            deepLinkedSpaceFile = nil
            selectedTab = .spaces

        case let .spaceDetail(slug):
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedSpaceFile = nil
            deepLinkedSpaceSlug = slug
            selectedTab = .spaces

        case let .spaceFile(slug, path):
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedSpaceSlug = slug
            deepLinkedSpaceFile = DeepLinkedSpaceFileTarget(slug: slug, path: path)
            selectedTab = .spaces

        case let .spaceKB(slug, path):
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedSpaceSlug = slug
            if let cleanPath = Self.nonBlank(path), Self.looksLikePreviewableFilePath(cleanPath) {
                deepLinkedSpaceFile = DeepLinkedSpaceFileTarget(slug: slug, path: cleanPath)
            } else {
                deepLinkedSpaceFile = nil
            }
            selectedTab = .spaces

        case let .spaceTable(slug, _), let .spaceOntology(slug, _):
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            deepLinkedSpaceFile = nil
            deepLinkedSpaceSlug = slug
            selectedTab = .spaces

        case let .kb(spaceSlug, path):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = .kb(spaceSlug: spaceSlug, path: path)

        case let .tables(spaceSlug, tableID):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = .tables(spaceSlug: spaceSlug, tableID: tableID)

        case let .calendar(eventID):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = .calendar(eventID: eventID)

        case let .ontology(spaceSlug, namespace, objectType, objectID):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = .ontology(
                spaceSlug: spaceSlug,
                namespace: namespace,
                objectType: objectType,
                objectID: objectID
            )

        case .settings:
            guard activeServer != nil else {
                pendingDeepLink = link
                return
            }
            isAddingServer = false
            activeChatConversationID = nil
            activeWorkspaceModule = nil
            selectedTab = .settings
        }
    }

    public func clearDeepLinkedSpaceSelection() {
        deepLinkedSpaceSlug = nil
        deepLinkedSpaceFile = nil
    }

    public func focusSpacesSearch() {
        activeChatConversationID = nil
        selectedTab = .spaces
        spacesSearchFocusTrigger &+= 1
    }

    public func handleScenePhase(isActive: Bool, using container: AppContainer) async {
        isSceneActive = isActive
        await container.sseLifecycleController.setForeground(isActive)
        if isActive {
            foregroundRefreshTrigger &+= 1
            if let server = activeServer {
                startWorkspaceBackgroundMonitors(for: server, using: container)
                await replayPendingOutboxAndVoiceUploads(using: container)
            }
        } else {
            stopAuthEventStream()
            if let server = activeServer {
                await container.performBackgroundMaintenance(for: server.id)
            }
        }
    }

    // MARK: - Global Cmd+K Command Palette (Sub-Millisecond SQLite FTS5)

    public func openCommandPalette(using container: AppContainer) async {
        commandPaletteQuery = ""
        isCommandPalettePresented = true
        await updateCommandPaletteQuery("", using: container)
    }

    public func closeCommandPalette() {
        isCommandPalettePresented = false
    }

    public func updateCommandPaletteQuery(_ query: String, using container: AppContainer) async {
        commandPaletteQuery = query
        guard let server = activeServer else {
            commandPaletteResults = CommandPaletteEntry.defaultQuickActions
            return
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            var initial = CommandPaletteEntry.defaultQuickActions
            let recentConvs = ((try? await container.offlineCacheStore.readConversations(for: server.id)) ?? []).prefix(4)
            for conv in recentConvs {
                initial.append(
                    CommandPaletteEntry(
                        id: "recent:conv:\(conv.id)",
                        title: conv.title.isEmpty ? "工作区对话" : conv.title,
                        subtitle: conv.lastMessagePreview ?? "最近工作区会话",
                        systemImage: "bubble.left.and.bubble.right",
                        categoryLabel: "对话",
                        action: .openConversation(conversationID: conv.id)
                    )
                )
            }
            let cachedSpaces = ((try? await container.offlineCacheStore.readSpaces(for: server.id)) ?? []).prefix(4)
            for space in cachedSpaces {
                initial.append(
                    CommandPaletteEntry(
                        id: "recent:space:\(space.slug)",
                        title: space.name,
                        subtitle: space.description ?? space.slug,
                        systemImage: "folder",
                        categoryLabel: "空间",
                        action: .openSpace(slug: space.slug)
                    )
                )
            }
            commandPaletteResults = initial
            return
        }

        let ftsHits = await container.searchOfflineWorkspace(
            serverID: server.id,
            query: trimmed,
            limit: 20
        )
        var results = ftsHits.map(CommandPaletteEntry.fromOfflineSearchHit)
        let matchingActions = CommandPaletteEntry.defaultQuickActions.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.subtitle.localizedCaseInsensitiveContains(trimmed)
        }
        results.append(contentsOf: matchingActions)
        commandPaletteResults = results
    }

    public func executeCommandPaletteAction(
        _ action: CommandPaletteActionKind,
        onCreateConversation: (@MainActor () async -> Void)? = nil
    ) {
        isCommandPalettePresented = false
        switch action {
        case let .openConversation(conversationID):
            activeChatConversationID = conversationID
        case let .openSpace(slug):
            activeChatConversationID = nil
            deepLinkedSpaceFile = nil
            deepLinkedSpaceSlug = slug
            selectedTab = .spaces
        case let .openApproval(approvalID):
            activeChatConversationID = nil
            deepLinkedApprovalID = approvalID
            if !shouldShowApprovalsTab {
                pendingApprovalsCount = max(1, pendingApprovalsCount)
            }
            selectedTab = .approvals
        case .startVoiceCapture:
            pendingVoiceStartRequest = true
        case .createNewConversation:
            activeChatConversationID = nil
            selectedTab = .hub
            if let onCreateConversation {
                Task { await onCreateConversation() }
            }
        case let .switchTab(tab):
            activeChatConversationID = nil
            selectedTab = tab
        }
    }

    /// Refreshes `/api/v1/capabilities` (version skew & API major version gate) and
    /// `/api/v1/shell/bootstrap` (`mustChangePassword`, `allowedEntryOrigins`, `workspace-meetings`, `BrandConfig`).
    public func refreshWorkspaceControlPlane(using container: AppContainer) async {
        guard let server = activeServer else { return }
        let targetServerID = server.id
        let expectedGeneration = workspaceGeneration
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)

        if let capsResp = try? await container.apiClient.fetchCapabilities(baseURL: server.baseURL, ifNoneMatch: nil),
           let caps = capsResp.value,
           !Task.isCancelled,
           workspaceGeneration == expectedGeneration,
           activeServer?.id == targetServerID {
            activeVersionSkew = VersionSkewEvaluator.evaluate(
                clientVersion: container.clientVersion,
                capabilities: caps
            )
        }

        guard !Task.isCancelled,
              workspaceGeneration == expectedGeneration,
              activeServer?.id == targetServerID else {
            return
        }

        do {
            let bootResp = try await container.apiClient.fetchShellBootstrap(endpoint: endpoint, ifNoneMatch: nil)
            guard !Task.isCancelled,
                  workspaceGeneration == expectedGeneration,
                  activeServer?.id == targetServerID,
                  let bootstrap = bootResp.value else {
                return
            }
            brandConfig = bootstrap.brand
            container.themePreferenceStore.saveCachedBrandSync(bootstrap.brand, for: server.id)
            try? await container.offlineCacheStore.cacheBrand(bootstrap.brand, etag: bootResp.etag, for: server.id)
            guard !Task.isCancelled,
                  workspaceGeneration == expectedGeneration,
                  activeServer?.id == targetServerID else {
                return
            }
            updateOrgMode(bootstrap.me?.org?.mode ?? bootstrap.setup.mode)
            updatePendingApprovalsCount(bootstrap.pendingApprovalsCount)
            mustChangePasswordRequired = (bootstrap.me?.mustChangePassword == true)
            allowedEntryOrigins = bootstrap.uiManifest.allowedEntryOrigins
            workspaceMeetingsAvailable = bootstrap.uiManifest.isWorkspaceMeetingsAvailable(
                additionalCapabilities: bootstrap.capabilities
            )
            let resolvedBrandName = bootstrap.brand.brandNameZh ?? bootstrap.brand.brandName
            await syncApprovalsLiveActivity(
                workspaceName: resolvedBrandName.isEmpty ? server.name : resolvedBrandName,
                expectedGeneration: expectedGeneration,
                using: container
            )
            guard !Task.isCancelled,
                  workspaceGeneration == expectedGeneration,
                  activeServer?.id == targetServerID else {
                return
            }
            await container.indexWorkspaceInSpotlight(
                server: server,
                workspaceDisplayName: resolvedBrandName.isEmpty ? server.name : resolvedBrandName
            )
        } catch {
            guard !Task.isCancelled,
                  workspaceGeneration == expectedGeneration,
                  activeServer?.id == targetServerID else {
                return
            }
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                await handleSessionExpired(using: container)
            }
        }
    }

    /// Replays queued low-risk SQLite `OutboxMutation` drafts and flushes pending per-server
    /// offline voice capture segments whenever connectivity or foreground state is restored.
    public func replayPendingOutboxAndVoiceUploads(using container: AppContainer) async {
        guard activeServer != nil else { return }
        if isReplayingOutbox {
            pendingReplayPassRequested = true
            while isReplayingOutbox {
                await Task.yield()
            }
            return
        }
        isReplayingOutbox = true
        defer {
            isReplayingOutbox = false
            pendingReplayPassRequested = false
        }

        repeat {
            pendingReplayPassRequested = false
            await performSingleOutboxAndVoiceReplayPass(using: container)
        } while pendingReplayPassRequested && activeServer != nil
    }

    private func performSingleOutboxAndVoiceReplayPass(using container: AppContainer) async {
        guard let server = activeServer else { return }
        let targetServerID = server.id
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)

        let pendingMutations = (try? await container.offlineCacheStore.listPendingOutboxMutations(for: targetServerID)) ?? []
        for mutation in pendingMutations {
            guard activeServer?.id == targetServerID else { return }
            do {
                switch mutation.mutationType {
                case .chatMessageDraft:
                    guard let payloadData = mutation.payloadJSON.data(using: .utf8),
                          let draft = try? JSONDecoder().decode(OutboxChatDraftPayload.self, from: payloadData),
                          !draft.conversationID.isEmpty,
                          !draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        try? await container.offlineCacheStore.removeOutboxMutation(idempotencyKey: mutation.idempotencyKey)
                        continue
                    }
                    _ = try await container.apiClient.sendMessage(
                        endpoint: endpoint,
                        conversationID: draft.conversationID,
                        request: SendMessageRequest(content: draft.content)
                    )
                    try? await container.offlineCacheStore.removeOutboxMutation(idempotencyKey: mutation.idempotencyKey)

                case .meetingAudioChunk:
                    let engine = container.voiceCaptureEngine(for: targetServerID)
                    let summary = try await engine.flushPendingUploads(endpoint: endpoint)
                    if summary.remainingCount == 0 {
                        try? await container.offlineCacheStore.removeOutboxMutation(idempotencyKey: mutation.idempotencyKey)
                    }

                case .noteDraft, .commentDraft:
                    // Retained in SQLite outbox until dedicated mutation endpoints acknowledge delivery.
                    continue
                }
            } catch {
                let presented = HumanError.present(anyError: error)
                if presented.recoveryAction == .signInAgain {
                    await handleSessionExpired(using: container)
                    return
                }
                try? await container.offlineCacheStore.recordOutboxFailure(
                    idempotencyKey: mutation.idempotencyKey,
                    lastError: presented.diagnostic
                )
            }
        }

        if activeServer?.id == targetServerID {
            let voiceEngine = container.voiceCaptureEngine(for: targetServerID)
            _ = try? await voiceEngine.flushPendingUploads(endpoint: endpoint)
        }
    }

    /// Strictly sanitizes external URLs from `ui-manifest` / Tone IR callbacks against
    /// `serverBaseURL` and `UIManifest.allowedEntryOrigins` (`P0-1`).
    /// Never self-allowlists an arbitrary candidate origin; rejects protocol-relative `//`,
    /// userinfo `@`, backslashes, control characters, path traversal, and non-HTTPS schemes.
    public static func resolveExternalURL(
        serverBaseURL: String,
        candidate: String,
        allowedEntryOrigins: [String] = []
    ) -> URL? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }

        if trimmed.hasPrefix("/") {
            guard !trimmed.hasPrefix("//") else { return nil }
            guard case let .valid(normalizedPath) = SlotDegrader.validateUIEntryURL(trimmed, allowedEntryOrigins: []) else {
                return nil
            }
            guard let baseOrigin = FDBDeepLinkParser.normalizePairOrigin(serverBaseURL) else {
                return nil
            }
            let joined = baseOrigin + normalizedPath
            guard let comps = URLComponents(string: joined),
                  comps.user == nil,
                  comps.password == nil,
                  let host = comps.host,
                  !host.isEmpty else {
                return nil
            }
            return comps.url
        }

        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              let rawHost = comps.host,
              !rawHost.isEmpty else {
            return nil
        }
        if let port = comps.port, !(1...65_535).contains(port) {
            return nil
        }

        // Build strict trusted HTTPS origin set from serverBaseURL + explicit ui-manifest allowed_entry_origins.
        var trustedOrigins: [String] = []
        if let normalizedServerOrigin = FDBDeepLinkParser.normalizePairOrigin(serverBaseURL),
           normalizedServerOrigin.lowercased().hasPrefix("https://") {
            trustedOrigins.append(normalizedServerOrigin)
        }
        for rawAllowed in allowedEntryOrigins {
            if let normalizedAllowed = FDBDeepLinkParser.normalizePairOrigin(rawAllowed),
               normalizedAllowed.lowercased().hasPrefix("https://"),
               !trustedOrigins.contains(normalizedAllowed) {
                trustedOrigins.append(normalizedAllowed)
            }
        }
        guard !trustedOrigins.isEmpty else {
            return nil
        }

        guard case let .valid(normalized) = SlotDegrader.validateUIEntryURL(
            trimmed,
            allowedEntryOrigins: trustedOrigins
        ) else {
            return nil
        }
        return URL(string: normalized)
    }

    public static func resetOnboardingState(_ viewModel: OnboardingViewModel) {
        viewModel.resetForNewServer()
        viewModel.authenticatedProfile = nil
    }

    private func syncApprovalsLiveActivity(
        workspaceName: String? = nil,
        expectedGeneration: UInt64? = nil,
        using container: AppContainer
    ) async {
        guard let server = activeServer else { return }
        let targetServerID = server.id
        let gen = expectedGeneration ?? workspaceGeneration
        let displayName = workspaceName ?? (brandConfig?.brandNameZh ?? brandConfig?.brandName) ?? server.name
        if pendingApprovalsCount > 0 {
            let cachedApprovals = (try? await container.offlineCacheStore.readApprovals(for: server.id)) ?? []
            guard !Task.isCancelled, workspaceGeneration == gen, activeServer?.id == targetServerID else {
                return
            }
            let highestRisk = cachedApprovals
                .filter { $0.status == .pending }
                .map { FDBApprovalRiskSummaryTier.from($0.riskLevel) }
                .max() ?? .medium
            await container.liveActivityController.syncApprovalCountdownActivity(
                serverID: server.id,
                workspaceName: displayName,
                state: FDBApprovalCountdownLiveState(
                    workspaceName: displayName,
                    pendingCount: pendingApprovalsCount,
                    highestRiskTier: highestRisk
                )
            )
        } else {
            guard !Task.isCancelled, workspaceGeneration == gen, activeServer?.id == targetServerID else {
                return
            }
            await container.liveActivityController.syncApprovalCountdownActivity(
                serverID: server.id,
                workspaceName: displayName,
                state: nil
            )
        }
    }

    // MARK: - Private Control-Plane Monitors & Helpers

    private func startWorkspaceBackgroundMonitors(for server: ServerProfile, using container: AppContainer) {
        if isSceneActive {
            startAuthEventStream(for: server, using: container)
        }
        startNetworkMonitorIfNeeded(using: container)
    }

    private func stopWorkspaceBackgroundMonitors() {
        workspaceBootstrapTask?.cancel()
        workspaceBootstrapTask = nil
        stopAuthEventStream()
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func scheduleWorkspaceBootstrapAndReplay(for serverID: String, using container: AppContainer) {
        workspaceBootstrapTask?.cancel()
        workspaceBootstrapTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.activeServer?.id == serverID else { return }
            await self.refreshWorkspaceControlPlane(using: container)
            guard !Task.isCancelled, self.activeServer?.id == serverID else { return }
            await self.replayPendingOutboxAndVoiceUploads(using: container)
        }
    }

    private func startAuthEventStream(for server: ServerProfile, using container: AppContainer) {
        if authEventStreamServerID == server.id, authEventsTask != nil {
            return
        }
        stopAuthEventStream()
        authEventStreamServerID = server.id
        lastAuthEventID = nil
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)
        let targetServerID = server.id
        let expectedGeneration = workspaceGeneration

        authEventsTask = Task { [weak self] in
            defer {
                if let self,
                   self.authEventStreamServerID == targetServerID,
                   self.workspaceGeneration == expectedGeneration {
                    self.authEventsTask = nil
                    self.authEventStreamServerID = nil
                }
            }
            var backoffMs: UInt64 = 1_000
            while !Task.isCancelled {
                guard let self,
                      self.isSceneActive,
                      self.workspaceGeneration == expectedGeneration,
                      self.activeServer?.id == targetServerID else {
                    break
                }
                let resumeID = self.lastAuthEventID
                do {
                    let stream = container.sseClient.streamAuthEvents(endpoint: endpoint, lastEventID: resumeID)
                    for try await frame in stream {
                        if Task.isCancelled { break }
                        if let eventID = frame.id, !eventID.isEmpty {
                            self.lastAuthEventID = eventID
                        }
                        backoffMs = 1_000
                        if Self.isSessionRevocationAuthEvent(frame) {
                            // Detach task handle before handleSessionExpired -> transitionAfterServerEnded
                            // calls stopAuthEventStream(), preventing self-cancellation mid-teardown.
                            self.authEventsTask = nil
                            self.authEventStreamServerID = nil
                            await self.handleSessionExpired(using: container)
                            return
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                    let presented = HumanError.present(anyError: error)
                    if presented.recoveryAction == .signInAgain, self.activeServer?.id == targetServerID {
                        self.authEventsTask = nil
                        self.authEventStreamServerID = nil
                        await self.handleSessionExpired(using: container)
                        return
                    }
                }
                if Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(backoffMs))
                backoffMs = min(30_000, backoffMs * 2)
            }
        }
    }

    private func stopAuthEventStream() {
        authEventsTask?.cancel()
        authEventsTask = nil
        authEventStreamServerID = nil
    }

    private func startNetworkMonitorIfNeeded(using container: AppContainer) {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isSatisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let transitionedOnline = !self.wasNetworkSatisfied && isSatisfied
                self.wasNetworkSatisfied = isSatisfied
                if transitionedOnline, self.activeServer != nil {
                    await self.replayPendingOutboxAndVoiceUploads(using: container)
                }
            }
        }
        let queue = DispatchQueue(label: "com.fdbase.mobile.shell.path-monitor")
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private static func isSessionRevocationAuthEvent(_ frame: SSEFrame) -> Bool {
        let revocationTokens: Set<String> = [
            "session_revoked",
            "auth_revoked",
            "token_revoked",
            "session_expired",
            "user_disabled",
            "kill_switch",
            "force_logout",
        ]
        let rawEvent = frame.event.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if revocationTokens.contains(rawEvent) {
            return true
        }
        let trimmedData = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedData.isEmpty,
           let jsonData = trimmedData.data(using: .utf8),
           let payload = try? JSONDecoder().decode([String: AnyJSONValue].self, from: jsonData) {
            for field in ["type", "event", "action", "reason"] {
                if let val = payload[field]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   revocationTokens.contains(val) {
                    return true
                }
            }
        }
        return false
    }

    private static func looksLikePreviewableFilePath(_ path: String) -> Bool {
        guard let lastComponent = path.split(separator: "/").last else { return false }
        return lastComponent.contains(".")
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func transitionAfterServerEnded(
        _ endedServer: ServerProfile,
        clearInMemorySPKIPins: Bool,
        using container: AppContainer
    ) async {
        stopAuthEventStream()
        if clearInMemorySPKIPins {
            await container.evictSPKIPins(for: endedServer.id)
        }

        let profiles = (try? await container.offlineCacheStore.listServerProfiles()) ?? []
        var nextServer: ServerProfile?
        for candidate in profiles where candidate.id != endedServer.id {
            await container.hydrateSPKIPins(for: candidate.id, baseURL: candidate.baseURL)
            let creds = try? await container.credentialVault.readCredentials(for: candidate.id)
            if creds?.hasAuthSecret == true {
                nextServer = candidate
                break
            }
        }

        orgMode = nil
        pendingApprovalsCount = 0
        allowedEntryOrigins = []
        activeVersionSkew = nil
        skewWarningDismissed = false
        mustChangePasswordRequired = false
        workspaceMeetingsAvailable = false
        isAddingServer = false
        activeChatConversationID = nil
        activeWorkspaceModule = nil
        deepLinkedApprovalID = nil
        deepLinkedSpaceSlug = nil
        deepLinkedSpaceFile = nil
        selectedTab = .hub

        if let nextServer {
            try? await container.offlineCacheStore.setActiveServer(serverID: nextServer.id)
            brandConfig = (try? await container.offlineCacheStore.readBrand(for: nextServer.id))
                ?? container.themePreferenceStore.loadCachedBrandSync(for: nextServer.id)
            activeServer = nextServer
            startWorkspaceBackgroundMonitors(for: nextServer, using: container)
            scheduleWorkspaceBootstrapAndReplay(for: nextServer.id, using: container)
        } else {
            brandConfig = nil
            activeServer = nil
            stopWorkspaceBackgroundMonitors()
        }
    }
}

/// Top-level SwiftUI root hosted by `App/FDBaseApp.swift`.
/// System `.onOpenURL` is handled once per window scene to avoid duplicate deep-link dispatch.
public struct FDBAppRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private let router: FDBAppShellRouter
    private let injectedContainer: AppContainer?
    @State private var onboardingViewModel: OnboardingViewModel?

    public init(router: FDBAppShellRouter, container: AppContainer? = nil) {
        self.router = router
        self.injectedContainer = container
    }

    private var activeContainer: AppContainer {
        injectedContainer ?? AppContainer.sharedLive
    }

    public var body: some View {
        let toneTheme = ToneTheme(brandOverride: router.brandConfig?.palette?.toToneBrandOverride())

        rootContent
            .toneTheme(toneTheme)
            .preferredColorScheme(preferredColorScheme(for: router.themeMode))
            .task {
                let container = activeContainer
                let vm = ensureOnboardingViewModel(using: container)
                await router.restoreSession(using: container)
                for queuedRoute in FDBSystemDeepLinkBridge.shared.drainPendingRoutes() {
                    await router.consumeSystemRoute(queuedRoute, onboardingViewModel: vm)
                }
                if let pending = router.activeDeepLink {
                    router.activeDeepLink = nil
                    await router.consumeDeepLink(pending, onboardingViewModel: vm)
                }
            }
            .task {
                let container = activeContainer
                for await route in FDBSystemDeepLinkBridge.shared.routesStream() {
                    let vm = ensureOnboardingViewModel(using: container)
                    await router.consumeSystemRoute(route, onboardingViewModel: vm)
                }
            }
            .onChange(of: router.activeDeepLink) { _, nextLink in
                guard !router.isRestoringSession, let nextLink else { return }
                router.activeDeepLink = nil
                let vm = ensureOnboardingViewModel(using: activeContainer)
                Task {
                    await router.consumeDeepLink(nextLink, onboardingViewModel: vm)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                let container = activeContainer
                Task {
                    await router.handleScenePhase(isActive: newPhase == .active, using: container)
                }
            }
            .sheet(
                item: Binding(
                    get: { router.pendingCrashReport },
                    set: { next in
                        if next == nil {
                            router.snoozePendingCrashSheet()
                        }
                    }
                )
            ) { report in
                let container = activeContainer
                CrashRecoverySheet(
                    report: report,
                    isSending: router.isSendingCrashReport,
                    error: router.crashRecoveryError,
                    onSend: { note in
                        Task { await router.sendPendingCrash(userNote: note, using: container) }
                    },
                    onDiscard: {
                        Task { await router.discardPendingCrash(using: container) }
                    }
                )
                .id(report.id)
                .presentationDetents([.medium, .large])
            }
            .sheet(
                item: Binding(
                    get: { router.presentedExternalURL },
                    set: { router.presentedExternalURL = $0 }
                )
            ) { item in
                ExternalWebContainerView(url: item.url)
                    .ignoresSafeArea()
            }
    }

    @ViewBuilder
    private var rootContent: some View {
        let container = activeContainer
        if router.isRestoringSession {
            RestoringCanvasView()
        } else if router.activeServer == nil || router.isAddingServer {
            let vm = ensureOnboardingViewModel(using: container)
            OnboardingRootView(
                viewModel: vm,
                canNavigateBack: router.isAddingServer && router.activeServer != nil,
                onNavigateBack: {
                    FDBAppShellRouter.resetOnboardingState(vm)
                    router.isAddingServer = false
                }
            )
        } else if let server = router.activeServer {
            AuthenticatedShellView(
                server: server,
                router: router,
                container: container,
                onRequestAddServer: {
                    let vm = ensureOnboardingViewModel(using: container)
                    Task {
                        await router.beginAddingServer(onboardingViewModel: vm, using: container)
                    }
                },
                onOpenDeepLinkURI: { uri in
                    if let parsed = FDBDeepLinkParser.parse(uri) {
                        let vm = ensureOnboardingViewModel(using: container)
                        Task {
                            await router.consumeDeepLink(parsed, onboardingViewModel: vm)
                        }
                    }
                },
                onOpenExternalCandidate: { candidate in
                    openValidatedExternalCandidate(candidate, serverBaseURL: server.baseURL)
                }
            )
            .id(server.id)
        }
    }

    private func ensureOnboardingViewModel(using container: AppContainer) -> OnboardingViewModel {
        if let existing = onboardingViewModel {
            return existing
        }
        let routerRef = router
        let created = OnboardingViewModel(
            apiClient: container.apiClient,
            credentialVault: container.credentialVault,
            offlineCacheStore: container.offlineCacheStore,
            oidcLauncher: container.oidcAuthenticator,
            spkiPinRegistrar: container.spkiPinningDelegate,
            diagnosticsService: container.diagnosticsService,
            pairURIValidator: { rawURI, allowLoopback in
                switch PairCodeURIValidator.validate(rawURI, allowDebugLoopbackHTTP: allowLoopback) {
                case let .valid(parsed):
                    return .valid(origin: parsed.origin, code: parsed.code, spkiPin: parsed.spkiPin)
                case let .invalid(reason):
                    return .invalid(reason: reason.rawValue)
                }
            },
            clientVersion: container.clientVersion,
            allowLoopbackHTTP: container.allowLoopbackHTTP,
            deviceName: container.deviceName,
            onAuthenticated: { [weak routerRef] profile in
                guard let routerRef else { return }
                let previousID = routerRef.activeServer?.id
                routerRef.handleAuthenticated(profile)
                Task { @MainActor in
                    if let vm = self.onboardingViewModel {
                        await routerRef.completeAuthentication(
                            profile,
                            previousServerID: previousID,
                            onboardingViewModel: vm,
                            using: container
                        )
                    }
                }
            }
        )
        Task { @MainActor in
            if self.onboardingViewModel == nil {
                self.onboardingViewModel = created
            }
        }
        return created
    }

    private func openValidatedExternalCandidate(_ candidate: String, serverBaseURL: String) {
        guard let resolved = FDBAppShellRouter.resolveExternalURL(
            serverBaseURL: serverBaseURL,
            candidate: candidate,
            allowedEntryOrigins: router.allowedEntryOrigins
        ) else {
            return
        }
        #if canImport(SafariServices) && os(iOS)
        router.presentedExternalURL = PresentedExternalURL(url: resolved)
        #else
        openURL(resolved)
        #endif
    }

    private func preferredColorScheme(for mode: ThemeMode) -> ColorScheme? {
        switch mode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

private struct RestoringCanvasView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        theme.colors.bg.color(for: colorScheme)
            .ignoresSafeArea()
    }
}

#if canImport(SafariServices) && os(iOS)
private struct ExternalWebContainerView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        config.barCollapsingEnabled = true
        let controller = SFSafariViewController(url: url, configuration: config)
        controller.dismissButtonStyle = .close
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#else
private struct ExternalWebContainerView: View {
    let url: URL
    var body: some View {
        Text(url.absoluteString)
    }
}
#endif

/// Per-server tab ViewModel holder created once per `server.id` so SwiftUI `View.init`
/// re-evaluations never allocate or reset any of the 4 feature ViewModels.
@MainActor
private final class WorkspaceSpaceSlugResolver {
    var resolve: @MainActor () -> String? = { nil }
}

@MainActor
private final class WorkspaceTabCoordinator {
    let serverID: String
    let ontologyRuntime: ToneIROntologyRuntime
    let hubViewModel: HubViewModel
    let approvalsViewModel: ApprovalsViewModel
    let spacesViewModel: SpacesViewModel
    let settingsViewModel: SettingsViewModel
    let voiceController: VoiceCaptureShellController

    init(
        server: ServerProfile,
        router: FDBAppShellRouter,
        container: AppContainer,
        onRequestAddServer: @escaping @MainActor () -> Void,
        onOpenDeepLinkURI: @escaping @MainActor (String) -> Void,
        onOpenExternalCandidate: @escaping @MainActor (String) -> Void
    ) {
        self.serverID = server.id
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)
        let sessionExpiredHandler: @MainActor () -> Void = {
            Task { await router.handleSessionExpired(using: container) }
        }

        let spaceSlugResolver = WorkspaceSpaceSlugResolver()
        let sharedOntologyRuntime = ToneIROntologyRuntime(
            endpoint: endpoint,
            apiClient: container.apiClient,
            defaultSpaceSlugProvider: { spaceSlugResolver.resolve() }
        )
        self.ontologyRuntime = sharedOntologyRuntime

        self.hubViewModel = HubViewModel(
            endpoint: endpoint,
            apiClient: container.apiClient,
            offlineCacheStore: container.offlineCacheStore,
            fallbackWorkspaceName: server.name,
            onOpenConversation: { convID in
                router.activeChatConversationID = convID
            },
            onOpenApprovals: {
                router.selectedTab = .approvals
            },
            onOpenSpace: { slug in
                router.deepLinkedSpaceFile = nil
                router.deepLinkedSpaceSlug = slug
                router.selectedTab = .spaces
            },
            onOpenDeepLink: onOpenDeepLinkURI,
            onOpenExternalURL: onOpenExternalCandidate,
            onBrandUpdated: { brand in
                router.brandConfig = brand
                container.themePreferenceStore.saveCachedBrandSync(brand, for: server.id)
            },
            onPendingApprovalsCountChanged: { count in
                router.updatePendingApprovalsCount(count)
            },
            onSessionExpired: sessionExpiredHandler,
            onOrgModeChanged: { mode in
                router.updateOrgMode(mode)
            },
            ontologyRuntime: sharedOntologyRuntime
        )

        self.approvalsViewModel = ApprovalsViewModel(
            endpoint: endpoint,
            apiClient: container.apiClient,
            offlineCacheStore: container.offlineCacheStore,
            biometricAuth: container.biometricAuth,
            onPendingCountChanged: { count in
                router.updatePendingApprovalsCount(count)
            },
            onSessionExpired: sessionExpiredHandler
        )

        self.spacesViewModel = SpacesViewModel(
            endpoint: endpoint,
            apiClient: container.apiClient,
            offlineCacheStore: container.offlineCacheStore,
            onOpenExternalURL: onOpenExternalCandidate,
            onSessionExpired: sessionExpiredHandler,
            onOpenDeepLink: onOpenDeepLinkURI,
            ontologyRuntime: sharedOntologyRuntime
        )

        spaceSlugResolver.resolve = { [weak spacesVM = self.spacesViewModel, weak hubVM = self.hubViewModel] in
            spacesVM?.activeSpace?.slug ?? hubVM?.spaces.first?.slug
        }

        self.settingsViewModel = SettingsViewModel(
            endpoint: endpoint,
            apiClient: container.apiClient,
            credentialVault: container.credentialVault,
            offlineCacheStore: container.offlineCacheStore,
            themePreferenceStore: container.themePreferenceStore,
            diagnosticsService: container.diagnosticsService,
            appVersion: container.clientVersion,
            onThemeModeChanged: { mode in
                router.themeMode = mode
            },
            onServerSwitched: { switched in
                Task { await router.handleServerSwitched(switched, using: container) }
            },
            onAddServerRequested: {
                onRequestAddServer()
            },
            onLoggedOut: {
                Task { await router.handleLoggedOut(using: container) }
            },
            onSessionExpired: sessionExpiredHandler
        )

        self.voiceController = VoiceCaptureShellController()
    }
}

private struct AuthenticatedShellView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let server: ServerProfile
    @Bindable var router: FDBAppShellRouter
    let container: AppContainer
    let onRequestAddServer: @MainActor () -> Void
    let onOpenDeepLinkURI: @MainActor (String) -> Void
    let onOpenExternalCandidate: @MainActor (String) -> Void

    @State private var coordinator: WorkspaceTabCoordinator?

    private var activeCoordinator: WorkspaceTabCoordinator {
        if let coordinator, coordinator.serverID == server.id {
            return coordinator
        }
        return WorkspaceTabCoordinator(
            server: server,
            router: router,
            container: container,
            onRequestAddServer: onRequestAddServer,
            onOpenDeepLinkURI: onOpenDeepLinkURI,
            onOpenExternalCandidate: onOpenExternalCandidate
        )
    }

    var body: some View {
        let tabs = activeCoordinator

        Group {
            if router.isHardBlockedByVersionSkew,
               case let .hardBlock(clientVer, requiredVer) = router.activeVersionSkew {
                VersionHardBlockView(
                    workspaceName: server.name,
                    clientVersion: clientVer,
                    requiredVersion: requiredVer,
                    onSwitchWorkspace: onRequestAddServer,
                    onSignOut: {
                        Task { await router.handleLoggedOut(using: container) }
                    }
                )
            } else if let moduleDestination = router.activeWorkspaceModule {
                WorkspaceModuleHostView(
                    endpoint: ServerEndpoint(serverID: server.id, baseURL: server.baseURL),
                    destination: moduleDestination,
                    container: container,
                    onNavigateBack: {
                        router.activeWorkspaceModule = nil
                    },
                    onSessionExpired: {
                        Task { await router.handleSessionExpired(using: container) }
                    },
                    onOpenDeepLink: onOpenDeepLinkURI,
                    onOpenExternalURL: onOpenExternalCandidate
                )
                .id("\(server.id)::\(moduleDestination.id)")
            } else {
                NavigationStack(path: chatNavigationBinding) {
                    adaptiveWorkspaceLayout(tabs: tabs)
                        .navigationDestination(for: String.self) { conversationID in
                            ChatHostView(
                                endpoint: ServerEndpoint(serverID: server.id, baseURL: server.baseURL),
                                conversationID: conversationID,
                                container: container,
                                ontologyRuntime: tabs.ontologyRuntime,
                                onNavigateBack: {
                                    router.activeChatConversationID = nil
                                },
                                onSessionRevoked: {
                                    Task { await router.handleSessionExpired(using: container) }
                                },
                                onOpenDeepLink: onOpenDeepLinkURI,
                                onOpenExternalURL: onOpenExternalCandidate
                            )
                            .id("\(server.id)::\(conversationID)")
                            .hidePlatformNavigationBar()
                        }
                }
            }
        }
        .toneIROntologyRuntime(tabs.ontologyRuntime)
        .background( keyboardShortcutsOverlay(tabs: tabs) )
        .task(id: server.id) {
            if coordinator?.serverID != server.id {
                coordinator = tabs
            }
            await tabs.voiceController.refresh(
                for: server.id,
                workspaceName: server.name,
                using: container
            )
            await container.indexWorkspaceInSpotlight(
                server: server,
                workspaceDisplayName: tabs.hubViewModel.workspaceName
            )
            if router.pendingVoiceStartRequest {
                router.pendingVoiceStartRequest = false
                await tabs.voiceController.startRecording(
                    server: server,
                    preferredSpaceSlug: tabs.spacesViewModel.activeSpace?.slug,
                    using: container
                )
            }
            if let fileTarget = router.deepLinkedSpaceFile {
                await openDeepLinkedFile(fileTarget, spacesViewModel: tabs.spacesViewModel)
            }
        }
        .onChange(of: router.pendingVoiceStartRequest) { _, requested in
            guard requested else { return }
            router.pendingVoiceStartRequest = false
            Task {
                await tabs.voiceController.startRecording(
                    server: server,
                    preferredSpaceSlug: tabs.spacesViewModel.activeSpace?.slug,
                    using: container
                )
            }
        }
        .onChange(of: router.activeChatConversationID) { oldConvID, newConvID in
            if oldConvID != nil && newConvID == nil {
                Task {
                    await tabs.hubViewModel.refreshOnForegroundIfNeeded()
                    await container.indexWorkspaceInSpotlight(
                        server: server,
                        workspaceDisplayName: tabs.hubViewModel.workspaceName
                    )
                }
            }
        }
        .onChange(of: router.foregroundRefreshTrigger) { _, _ in
            Task {
                await tabs.hubViewModel.refreshOnForegroundIfNeeded()
                await container.indexWorkspaceInSpotlight(
                    server: server,
                    workspaceDisplayName: tabs.hubViewModel.workspaceName
                )
            }
        }
        .onChange(of: router.deepLinkedSpaceFile) { _, nextTarget in
            guard let nextTarget else { return }
            Task {
                await openDeepLinkedFile(nextTarget, spacesViewModel: tabs.spacesViewModel)
            }
        }
        .onChange(of: tabs.spacesViewModel.pane) { oldPane, newPane in
            if oldPane != .list && newPane == .list && router.deepLinkedSpaceSlug != nil {
                router.clearDeepLinkedSpaceSelection()
            }
        }
        .onChange(of: router.selectedTab) { oldTab, newTab in
            if oldTab == .spaces && newTab != .spaces && tabs.spacesViewModel.pane == .list {
                router.clearDeepLinkedSpaceSelection()
            }
            if newTab == .hub && oldTab != .hub {
                Task {
                    await tabs.hubViewModel.refreshOnForegroundIfNeeded()
                }
            }
        }
        .onChange(of: router.commandPaletteQuery) { _, nextQuery in
            guard router.isCommandPalettePresented else { return }
            Task {
                await router.updateCommandPaletteQuery(nextQuery, using: container)
            }
        }
        .onDisappear {
            tabs.voiceController.stopPolling()
        }
        .sheet(isPresented: $router.isCommandPalettePresented) {
            ShellCommandPaletteSheet(
                query: $router.commandPaletteQuery,
                entries: router.commandPaletteResults,
                onSelect: { entry in
                    router.executeCommandPaletteAction(entry.action) {
                        await tabs.hubViewModel.createNewConversation()
                    }
                },
                onClose: {
                    router.closeCommandPalette()
                }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(
            item: Binding(
                get: { tabs.voiceController.pendingPromotion },
                set: { next in
                    if next == nil {
                        tabs.voiceController.dismissPromotion()
                    }
                }
            )
        ) { context in
            ToneSheet(
                title: "分享录音纪要",
                onClose: { tabs.voiceController.dismissPromotion() }
            ) {
                ScrollView {
                    ToneMeetingPromotionCard(
                        model: ToneMeetingPromotionCardModel(
                            meetingTitle: context.meetingTitle,
                            sourceSpaceName: "个人空间",
                            targetSpaces: context.targetSpaces,
                            isSubmitting: tabs.voiceController.isPromoting,
                            error: tabs.voiceController.promotionError.map { err in
                                ToneErrorUiModel(
                                    title: err.title,
                                    message: err.message,
                                    diagnostic: err.diagnostic
                                )
                            }
                        ),
                        draft: Binding(
                            get: { tabs.voiceController.promotionDraft },
                            set: { tabs.voiceController.promotionDraft = $0 }
                        ),
                        onConfirm: {
                            Task {
                                await tabs.voiceController.confirmPromotion(
                                    server: server,
                                    using: container
                                )
                            }
                        },
                        onCancel: {
                            tabs.voiceController.dismissPromotion()
                        }
                    )
                    .padding(ToneTokens.Spacing.space4)
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var chatNavigationBinding: Binding<[String]> {
        Binding(
            get: {
                if let convID = router.activeChatConversationID, !convID.isEmpty {
                    return [convID]
                }
                return []
            },
            set: { nextPath in
                router.activeChatConversationID = nextPath.last
            }
        )
    }

    @ViewBuilder
    private func adaptiveWorkspaceLayout(tabs: WorkspaceTabCoordinator) -> some View {
        if horizontalSizeClass == .regular {
            NavigationSplitView {
                regularSidebar(tabs: tabs)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 248, max: 280)
                    .hidePlatformNavigationBar()
            } detail: {
                VStack(spacing: 0) {
                    controlPlaneBannersAndVoiceBar(tabs: tabs)
                    keepAliveTabContent(tabs: tabs)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.colors.bg.color(for: colorScheme))
                .hidePlatformNavigationBar()
            }
        } else {
            VStack(spacing: 0) {
                controlPlaneBannersAndVoiceBar(tabs: tabs)
                keepAliveTabContent(tabs: tabs)
                compactBottomTabBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
            .hidePlatformNavigationBar()
        }
    }

    private func regularSidebar(tabs: WorkspaceTabCoordinator) -> some View {
        VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space0_5) {
                Text(tabs.hubViewModel.workspaceName.isEmpty ? server.name : tabs.hubViewModel.workspaceName)
                    .toneFont(.lg, weight: .semibold)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    .lineLimit(1)
                if !tabs.hubViewModel.userDisplayName.isEmpty {
                    Text(tabs.hubViewModel.userDisplayName)
                        .toneFont(.xs, weight: .regular)
                        .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, ToneTokens.Spacing.space3)
            .padding(.top, ToneTokens.Spacing.space4)

            let visible = router.visibleTabs
            VStack(spacing: ToneTokens.Spacing.space1) {
                ForEach(visible, id: \.rawValue) { tab in
                    let isSelected = router.selectedTab == tab
                    Button {
                        router.selectedTab = tab
                    } label: {
                        HStack(spacing: ToneTokens.Spacing.space2) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: ToneTokens.TouchTargets.iconMd, weight: .medium))
                                .frame(width: ToneTokens.TouchTargets.iconLg)
                            Text(tab.title)
                                .toneFont(.sm, weight: isSelected ? .semibold : .regular)
                            Spacer()
                            if tab == .approvals && router.pendingApprovalsCount > 0 {
                                ToneBadge("\(router.pendingApprovalsCount)", tone: .warning)
                            }
                        }
                        .foregroundStyle(
                            isSelected
                                ? theme.colors.ink.color(for: colorScheme)
                                : theme.colors.inkSecondary.color(for: colorScheme)
                        )
                        .padding(.horizontal, ToneTokens.Spacing.space3)
                        .frame(minHeight: ToneTokens.TouchTargets.iosMinPt)
                        .background(
                            isSelected
                                ? theme.colors.bgCard.color(for: colorScheme)
                                : Color.clear
                        )
                        .clipShape(.rect(cornerRadius: ToneTokens.Radii.md, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("fdb.tab.\(tab.rawValue)")
                }
            }
            .padding(.horizontal, ToneTokens.Spacing.space2)

            Spacer()

            VStack(spacing: ToneTokens.Spacing.space2) {
                commandPaletteTriggerButton
                voiceQuickTriggerButton(tabs: tabs, identifier: "voice_capture_sidebar_open_btn")
            }
            .padding(.horizontal, ToneTokens.Spacing.space3)
            .padding(.bottom, ToneTokens.Spacing.space4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.colors.bgSurface.color(for: colorScheme))
    }

    @ViewBuilder
    private func controlPlaneBannersAndVoiceBar(tabs: WorkspaceTabCoordinator) -> some View {
        let voice = tabs.voiceController

        VStack(spacing: ToneTokens.Spacing.space2) {
            if router.mustChangePasswordRequired {
                ToneInlineBanner(
                    title: "需要更新初始登录密码",
                    message: "管理员要求首次登录后修改初始密码，以确保工作区账号安全。",
                    tone: .warning,
                    actionTitle: "前往修改"
                ) {
                    onOpenExternalCandidate("/settings/security")
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space2)
            }

            if !router.skewWarningDismissed,
               case let .warn(_, recommendedMin) = router.activeVersionSkew {
                ToneInlineBanner(
                    title: "建议升级至 v\(recommendedMin) 或更高版本",
                    message: "当前版本仍可正常使用，更新后可获得完整工作区新特性。",
                    tone: .info,
                    actionTitle: "知道了"
                ) {
                    router.skewWarningDismissed = true
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space2)
            }

            if voice.isPanelExpanded || voice.isActiveOrHasPendingWork {
                VStack(spacing: ToneTokens.Spacing.space2) {
                    HStack {
                        commandPaletteTriggerButton
                        Spacer()
                        if voice.snapshot.state == .idle && voice.snapshot.pendingUploadCount == 0 {
                            ToneButton(
                                "收起录音面板",
                                variant: .ghost,
                                accessibilityIdentifier: "voice_capture_collapse_btn"
                            ) {
                                voice.isPanelExpanded = false
                            }
                        }
                    }

                    ToneVoiceCaptureStatusBar(
                        model: VoiceCaptureToneBridge.statusBarModel(from: voice.snapshot),
                        onStart: {
                            Task {
                                await voice.startRecording(
                                    server: server,
                                    preferredSpaceSlug: tabs.spacesViewModel.activeSpace?.slug,
                                    using: container
                                )
                            }
                        },
                        onStop: {
                            Task {
                                let knownSpaces = tabs.spacesViewModel.spaces.isEmpty
                                    ? tabs.hubViewModel.spaces
                                    : tabs.spacesViewModel.spaces
                                await voice.stopAndFinalize(
                                    server: server,
                                    availableSpaces: knownSpaces,
                                    using: container
                                )
                            }
                        },
                        onResume: {
                            Task {
                                await voice.resumeRecording(server: server, using: container)
                            }
                        },
                        onRetryUploads: {
                            Task {
                                await voice.retryPendingUploads(server: server, using: container)
                            }
                        }
                    )
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("fdb.voice.bar")
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space2)
            } else {
                HStack(spacing: ToneTokens.Spacing.space2) {
                    if horizontalSizeClass != .regular {
                        commandPaletteTriggerButton
                    }
                    voiceQuickTriggerButton(tabs: tabs, identifier: "fdb.voice.bar")
                    if let feedback = voice.statusFeedbackMessage {
                        Text(feedback)
                            .toneFont(.xs, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, ToneTokens.Spacing.space4)
                .padding(.top, ToneTokens.Spacing.space2)
            }
        }
    }

    private var commandPaletteTriggerButton: some View {
        ToneButton(
            "搜索与指令",
            systemImage: "magnifyingglass",
            variant: .secondary,
            accessibilityIdentifier: "fdb.command_palette.trigger"
        ) {
            Task {
                await router.openCommandPalette(using: container)
            }
        }
    }

    private func voiceQuickTriggerButton(
        tabs: WorkspaceTabCoordinator,
        identifier: String = "fdb.voice.bar"
    ) -> some View {
        ToneButton(
            "随手录音",
            systemImage: "mic",
            variant: .secondary,
            accessibilityIdentifier: identifier
        ) {
            tabs.voiceController.statusFeedbackMessage = nil
            tabs.voiceController.isPanelExpanded = true
        }
    }

    /// Keeps all 4 Tab RootViews mounted in memory so switching tabs or pushing Chat never
    /// destroys scroll offsets, directory drill-down state, or loaded lists, while keeping
    /// inactive tabs strictly hidden from hit-testing and accessibility / XCUITest queries.
    private func keepAliveTabContent(tabs: WorkspaceTabCoordinator) -> some View {
        ZStack {
            tabLayer(for: .hub) {
                HubRootView(viewModel: tabs.hubViewModel)
            }

            if router.shouldShowApprovalsTab {
                tabLayer(for: .approvals) {
                    ApprovalsRootView(
                        viewModel: tabs.approvalsViewModel,
                        initialApprovalID: router.deepLinkedApprovalID,
                        onBackFromDeepLink: {
                            router.deepLinkedApprovalID = nil
                        }
                    )
                }
            }

            tabLayer(for: .spaces) {
                SpacesRootView(
                    viewModel: tabs.spacesViewModel,
                    initialSpaceSlug: router.deepLinkedSpaceSlug
                )
            }

            tabLayer(for: .settings) {
                VStack(spacing: 0) {
                    HStack(spacing: ToneTokens.Spacing.space3) {
                        Text(server.name)
                            .toneFont(.sm, weight: .semibold)
                            .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                            .lineLimit(1)
                        Spacer()
                        ToneButton(
                            "退出工作区",
                            systemImage: "rectangle.portrait.and.arrow.right",
                            variant: .dangerOutline,
                            isLoading: tabs.settingsViewModel.isLoggingOut,
                            accessibilityIdentifier: "fdb.settings.logout"
                        ) {
                            Task {
                                let pending = (try? await container.offlineCacheStore.listPendingOutboxMutations(for: server.id)) ?? []
                                if pending.isEmpty {
                                    await tabs.settingsViewModel.logout()
                                } else {
                                    await tabs.settingsViewModel.requestLogout()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, ToneTokens.Spacing.space4)
                    .padding(.vertical, ToneTokens.Spacing.space2)
                    .background(theme.colors.bgSurface.color(for: colorScheme))

                    SettingsRootView(viewModel: tabs.settingsViewModel)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var compactBottomTabBar: some View {
        let visible = router.visibleTabs
        return VStack(spacing: 0) {
            Rectangle()
                .fill(theme.colors.borderColor(subtle: true, for: colorScheme, contrast: colorSchemeContrast))
                .frame(height: 0.5)

            HStack(spacing: 0) {
                ForEach(visible, id: \.rawValue) { tab in
                    let isSelected = router.selectedTab == tab
                    let badgeCount = tab == .approvals ? router.pendingApprovalsCount : 0
                    Button {
                        ToneMotion.withToneAnimation(.snappy, reduceMotion: reduceMotion) {
                            router.selectedTab = tab
                        }
                    } label: {
                        VStack(spacing: ToneTokens.Spacing.space1) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: ToneTokens.TouchTargets.iconLg, weight: isSelected ? .semibold : .regular))
                                    .frame(width: ToneTokens.TouchTargets.iconXl, height: ToneTokens.TouchTargets.iconXl)

                                if badgeCount > 0 {
                                    Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                                        .toneFont(.xs, weight: .semibold, monospacedDigits: true)
                                        .foregroundStyle(theme.colors.inkOnDanger.color(for: colorScheme))
                                        .padding(.horizontal, ToneTokens.Spacing.space1)
                                        .background(theme.colors.dangerSolid.color(for: colorScheme))
                                        .toneClippedCapsule()
                                        .offset(x: 10, y: -6)
                                }
                            }
                            Text(tab.title)
                                .toneFont(.xs, weight: isSelected ? .semibold : .medium)
                                .lineLimit(1)
                        }
                        .foregroundStyle(
                            isSelected
                                ? theme.colors.ink.color(for: colorScheme)
                                : theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast)
                        )
                        .frame(maxWidth: .infinity, minHeight: ToneTokens.TouchTargets.mobileTabBarHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.title)
                    .accessibilityIdentifier("fdb.tab.\(tab.rawValue)")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .background(theme.colors.bgSurface.color(for: colorScheme))
        }
    }

    private func tabLayer<Content: View>(
        for tab: FDBMainTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isActive = router.selectedTab == tab
        return content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(isActive ? 1.0 : 0.0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }

    private func keyboardShortcutsOverlay(tabs: WorkspaceTabCoordinator) -> some View {
        ZStack {
            Button("打开指令面板") {
                Task {
                    await router.openCommandPalette(using: container)
                }
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("新建对话") {
                router.activeChatConversationID = nil
                router.selectedTab = .hub
                Task { await tabs.hubViewModel.createNewConversation() }
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("返回") {
                if router.isCommandPalettePresented {
                    router.closeCommandPalette()
                } else if router.activeChatConversationID != nil {
                    router.activeChatConversationID = nil
                } else if tabs.voiceController.isPanelExpanded && tabs.voiceController.snapshot.state == .idle {
                    tabs.voiceController.isPanelExpanded = false
                }
            }
            .keyboardShortcut(.cancelAction)
        }
        .opacity(0.0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func openDeepLinkedFile(
        _ target: DeepLinkedSpaceFileTarget,
        spacesViewModel: SpacesViewModel
    ) async {
        let syntheticHit = SearchHit(
            id: "deeplink:\(target.slug):\(target.path)",
            spaceSlug: target.slug,
            path: target.path,
            title: target.path,
            snippet: ""
        )
        await spacesViewModel.openSearchHit(syntheticHit)
        if router.deepLinkedSpaceFile == target {
            router.deepLinkedSpaceFile = nil
        }
    }
}

private struct VersionHardBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let workspaceName: String
    let clientVersion: String
    let requiredVersion: String
    let onSwitchWorkspace: () -> Void
    let onSignOut: () -> Void

    var body: some View {
        VStack(spacing: ToneTokens.Spacing.space6) {
            Spacer()
            ToneCard(elevation: .elevated) {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                    ToneBadge("需要更新版本", tone: .warning)

                    Text("请升级 FDBase 后继续访问「\(workspaceName)」")
                        .toneFont(.lg, weight: .semibold)
                        .foregroundStyle(theme.colors.ink.color(for: colorScheme))

                    Text("当前应用版本（v\(clientVersion)）低于此工作区要求的兼容标准（\(requiredVersion)）。升级应用后即可恢复连接，您也可以先切换至其他工作区。")
                        .toneFont(.sm, weight: .regular)
                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))

                    VStack(spacing: ToneTokens.Spacing.space2) {
                        ToneButton(
                            "连接或切换其他工作区",
                            variant: .primary,
                            fullWidth: true,
                            accessibilityIdentifier: "skew_switch_workspace_btn",
                            action: onSwitchWorkspace
                        )

                        ToneButton(
                            "退出当前工作区",
                            variant: .secondary,
                            fullWidth: true,
                            accessibilityIdentifier: "skew_logout_btn",
                            action: onSignOut
                        )
                    }
                }
            }
            .padding(.horizontal, ToneTokens.Spacing.space5)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.bg.color(for: colorScheme))
    }
}

private struct ChatHostView: View {
    @State private var viewModel: ChatViewModel
    let onNavigateBack: () -> Void

    init(
        endpoint: ServerEndpoint,
        conversationID: String,
        container: AppContainer,
        ontologyRuntime: ToneIROntologyRuntime? = nil,
        onNavigateBack: @escaping () -> Void,
        onSessionRevoked: @escaping @MainActor () -> Void,
        onOpenDeepLink: @escaping @MainActor (String) -> Void,
        onOpenExternalURL: @escaping @MainActor (String) -> Void
    ) {
        self.onNavigateBack = onNavigateBack
        self._viewModel = State(
            initialValue: ChatViewModel(
                endpoint: endpoint,
                conversationID: conversationID,
                apiClient: container.apiClient,
                sseClient: container.sseClient,
                offlineCacheStore: container.offlineCacheStore,
                onSessionRevoked: onSessionRevoked,
                onOpenDeepLink: onOpenDeepLink,
                onOpenExternalURL: onOpenExternalURL,
                ontologyRuntime: ontologyRuntime
            )
        )
    }

    var body: some View {
        ChatRootView(
            viewModel: viewModel,
            onNavigateBack: onNavigateBack
        )
        .overlay(alignment: .leading) {
            // Preserves native iOS left-edge swipe-back gesture when custom ToneHeaderBar hides UINavigationBar
            Color.clear
                .frame(width: 20)
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 24, coordinateSpace: .local)
                        .onEnded { value in
                            if value.translation.width > 64 && abs(value.translation.height) < 80 {
                                viewModel.disconnectStream()
                                onNavigateBack()
                            }
                        }
                )
                .accessibilityHidden(true)
        }
    }
}

private extension View {
    @ViewBuilder
    func hidePlatformNavigationBar() -> some View {
        #if os(iOS)
        toolbarVisibility(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }
}

private struct WorkspaceModuleHostView: View {
    let endpoint: ServerEndpoint
    let destination: FDBWorkspaceModuleDestination
    let container: AppContainer
    let onNavigateBack: () -> Void
    let onSessionExpired: @MainActor () -> Void
    let onOpenDeepLink: @MainActor (String) -> Void
    let onOpenExternalURL: @MainActor (String) -> Void

    var body: some View {
        switch destination {
        case let .kb(spaceSlug, path):
            KBHostView(
                endpoint: endpoint,
                spaceSlug: spaceSlug,
                path: path,
                container: container,
                onNavigateBack: onNavigateBack,
                onSessionExpired: onSessionExpired,
                onOpenDeepLink: onOpenDeepLink
            )
        case let .tables(spaceSlug, tableID):
            TablesHostView(
                endpoint: endpoint,
                spaceSlug: spaceSlug,
                tableID: tableID,
                container: container,
                onNavigateBack: onNavigateBack,
                onSessionExpired: onSessionExpired
            )
        case let .calendar(eventID):
            CalendarHostView(
                endpoint: endpoint,
                eventID: eventID,
                container: container,
                onNavigateBack: onNavigateBack,
                onOpenDeepLink: onOpenDeepLink,
                onOpenExternalURL: onOpenExternalURL,
                onSessionExpired: onSessionExpired
            )
        case let .ontology(spaceSlug, namespace, objectType, objectID):
            OntologyHostView(
                endpoint: endpoint,
                spaceSlug: spaceSlug,
                namespace: namespace,
                objectType: objectType,
                objectID: objectID,
                container: container,
                onNavigateBack: onNavigateBack,
                onOpenDeepLink: onOpenDeepLink,
                onSessionExpired: onSessionExpired
            )
        }
    }
}

private struct KBHostView: View {
    @State private var viewModel: KBViewModel
    let spaceSlug: String?
    let path: String?
    let onNavigateBack: () -> Void

    init(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        path: String?,
        container: AppContainer,
        onNavigateBack: @escaping () -> Void,
        onSessionExpired: @escaping @MainActor () -> Void,
        onOpenDeepLink: @escaping @MainActor (String) -> Void
    ) {
        self.spaceSlug = spaceSlug
        self.path = path
        self.onNavigateBack = onNavigateBack
        self._viewModel = State(
            initialValue: KBViewModel(
                endpoint: endpoint,
                apiClient: container.apiClient,
                offlineCacheStore: container.offlineCacheStore,
                onSessionExpired: onSessionExpired,
                onOpenDeepLink: onOpenDeepLink
            )
        )
    }

    var body: some View {
        KBRootView(
            viewModel: viewModel,
            initialSpaceSlug: spaceSlug,
            initialPath: path,
            onNavigateBack: onNavigateBack
        )
    }
}

private struct TablesHostView: View {
    @State private var viewModel: TablesViewModel
    let spaceSlug: String?
    let tableID: String?
    let onNavigateBack: () -> Void

    init(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        tableID: String?,
        container: AppContainer,
        onNavigateBack: @escaping () -> Void,
        onSessionExpired: @escaping @MainActor () -> Void
    ) {
        self.spaceSlug = spaceSlug
        self.tableID = tableID
        self.onNavigateBack = onNavigateBack
        self._viewModel = State(
            initialValue: TablesViewModel(
                endpoint: endpoint,
                apiClient: container.apiClient,
                onSessionExpired: onSessionExpired
            )
        )
    }

    var body: some View {
        TablesRootView(
            viewModel: viewModel,
            initialSpaceSlug: spaceSlug,
            initialTableID: tableID,
            onNavigateBack: onNavigateBack
        )
    }
}

private struct CalendarHostView: View {
    @State private var viewModel: CalendarViewModel
    let eventID: String?
    let onNavigateBack: () -> Void

    init(
        endpoint: ServerEndpoint,
        eventID: String?,
        container: AppContainer,
        onNavigateBack: @escaping () -> Void,
        onOpenDeepLink: @escaping @MainActor (String) -> Void,
        onOpenExternalURL: @escaping @MainActor (String) -> Void,
        onSessionExpired: @escaping @MainActor () -> Void
    ) {
        self.eventID = eventID
        self.onNavigateBack = onNavigateBack
        self._viewModel = State(
            initialValue: CalendarViewModel(
                endpoint: endpoint,
                apiClient: container.apiClient,
                onOpenDeepLink: onOpenDeepLink,
                onOpenExternalURL: onOpenExternalURL,
                onSessionExpired: onSessionExpired
            )
        )
    }

    var body: some View {
        CalendarRootView(
            viewModel: viewModel,
            initialEventID: eventID,
            onNavigateBack: onNavigateBack
        )
    }
}

private struct OntologyHostView: View {
    @State private var viewModel: OntologyViewModel
    let spaceSlug: String?
    let namespace: String?
    let objectType: String?
    let objectID: String?
    let onNavigateBack: () -> Void

    init(
        endpoint: ServerEndpoint,
        spaceSlug: String?,
        namespace: String?,
        objectType: String?,
        objectID: String?,
        container: AppContainer,
        onNavigateBack: @escaping () -> Void,
        onOpenDeepLink: @escaping @MainActor (String) -> Void,
        onSessionExpired: @escaping @MainActor () -> Void
    ) {
        self.spaceSlug = spaceSlug
        self.namespace = namespace
        self.objectType = objectType
        self.objectID = objectID
        self.onNavigateBack = onNavigateBack
        self._viewModel = State(
            initialValue: OntologyViewModel(
                endpoint: endpoint,
                apiClient: container.apiClient,
                onOpenDeepLink: onOpenDeepLink,
                onSessionExpired: onSessionExpired
            )
        )
    }

    var body: some View {
        OntologyRootView(
            viewModel: viewModel,
            initialSpaceSlug: spaceSlug,
            initialNamespace: namespace,
            initialObjectType: objectType,
            initialObjectID: objectID,
            onNavigateBack: onNavigateBack
        )
    }
}

private struct CrashRecoverySheet: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let report: PendingCrashReport
    let isSending: Bool
    let error: HumanError?
    let onSend: (String?) -> Void
    let onDiscard: () -> Void

    @State private var userNote: String = ""

    var body: some View {
        ToneSheet(title: "上次意外退出，帮我们修复它", onClose: onDiscard) {
            ScrollView {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                    Text("应用已自动移除所有凭据、令牌与个人路径信息。您可以补充当时正在执行的操作，或展开预览完整脱敏报告。")
                        .toneFont(.caption, weight: .regular)
                        .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))

                    if let error {
                        ToneHumanErrorView(error: error)
                    }

                    ToneTextField(
                        label: "补充说明（可选）",
                        placeholder: "例如：打开审批详情时意外退出",
                        text: $userNote,
                        isMultiline: true,
                        accessibilityIdentifier: "crash_recovery_note"
                    )

                    ToneL2Disclosure(
                        title: "预览脱敏诊断报告",
                        copyPayload: report.redactedPayloadJSON,
                        copyLabel: "复制脱敏报告"
                    ) {
                        Text(report.redactedPayloadJSON)
                            .toneFont(.code, weight: .regular)
                            .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    VStack(spacing: ToneTokens.Spacing.space2) {
                        ToneButton(
                            "发送报告",
                            variant: .primary,
                            isLoading: isSending,
                            fullWidth: true,
                            accessibilityIdentifier: "crash_recovery_send_btn"
                        ) {
                            onSend(userNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : userNote)
                        }

                        ToneButton(
                            "忽略",
                            variant: .secondary,
                            isDisabled: isSending,
                            fullWidth: true,
                            accessibilityIdentifier: "crash_recovery_discard_btn"
                        ) {
                            onDiscard()
                        }
                    }
                }
            }
        }
    }
}
