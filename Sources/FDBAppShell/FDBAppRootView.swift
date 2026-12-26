import FDBCore
import FDBDiagnostics
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FeatureApprovals
import FeatureChat
import FeatureHub
import FeatureOnboarding
import FeatureSettings
import FeatureSpaces
import SwiftUI
import ToneIR
import ToneUI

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

/// Composition root router & lifecycle coordinator for `FDBAppShell`.
@Observable
@MainActor
public final class FDBAppShellRouter {
    public var activeDeepLink: FDBDeepLink?
    public var isRestoringSession: Bool = true
    public var activeServer: ServerProfile?
    public var isAddingServer: Bool = false
    public var selectedTab: FDBMainTab = .hub
    public var activeChatConversationID: String?
    public var deepLinkedApprovalID: String?
    public var deepLinkedSpaceSlug: String?
    public var brandConfig: BrandConfig?
    public var themeMode: ThemeMode = .system
    public var orgMode: String?
    public var pendingApprovalsCount: Int = 0
    public var pendingCrashReport: PendingCrashReport?
    public var isSendingCrashReport: Bool = false
    public var crashRecoveryError: HumanError?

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

    public init(activeDeepLink: FDBDeepLink? = nil) {
        self.activeDeepLink = activeDeepLink
    }

    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        guard let parsed = FDBDeepLinkParser.parse(url) else {
            return false
        }
        activeDeepLink = parsed
        return true
    }

    public func restoreSession(using container: AppContainer) async {
        themeMode = await container.themePreferenceStore.loadThemeMode()

        let storedActive = try? await container.offlineCacheStore.getActiveServerProfile()
        let firstStored = (try? await container.offlineCacheStore.listServerProfiles())?.first
        let candidate = storedActive ?? firstStored

        if let server = candidate {
            await container.hydrateSPKIPins(for: server.id, baseURL: server.baseURL)
            let creds = try? await container.credentialVault.readCredentials(for: server.id)
            if creds?.hasAuthSecret == true {
                activeServer = server
                brandConfig = try? await container.offlineCacheStore.readBrand(for: server.id)
            } else {
                activeServer = nil
                brandConfig = nil
            }
        } else {
            activeServer = nil
            brandConfig = nil
        }

        let pendingCrashes = await container.diagnosticsService.listPendingCrashes()
        pendingCrashReport = pendingCrashes.first
        isRestoringSession = false

        let diagnostics = container.diagnosticsService
        let version = container.clientVersion
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        Task {
            _ = await diagnostics.sendTelemetryIfDue(appVersion: version, osVersion: osVersion)
        }
    }

    public func sendPendingCrash(userNote: String?, using container: AppContainer) async {
        guard let report = pendingCrashReport, !isSendingCrashReport else { return }
        isSendingCrashReport = true
        crashRecoveryError = nil
        do {
            try await container.diagnosticsService.sendPendingCrash(id: report.id, userNote: userNote)
            isSendingCrashReport = false
            let remaining = await container.diagnosticsService.listPendingCrashes()
            pendingCrashReport = remaining.first
        } catch {
            isSendingCrashReport = false
            crashRecoveryError = HumanError.present(anyError: error)
        }
    }

    public func discardPendingCrash(using container: AppContainer) async {
        guard let report = pendingCrashReport else { return }
        await container.diagnosticsService.discardPendingCrash(id: report.id)
        crashRecoveryError = nil
        let remaining = await container.diagnosticsService.listPendingCrashes()
        pendingCrashReport = remaining.first
    }

    public func handleAuthenticated(_ profile: ServerProfile) {
        activeServer = profile
        brandConfig = nil
        orgMode = nil
        pendingApprovalsCount = 0
        isAddingServer = false
        activeChatConversationID = nil
        deepLinkedApprovalID = nil
        deepLinkedSpaceSlug = nil
        selectedTab = .hub
    }

    public func handleServerSwitched(_ server: ServerProfile, using container: AppContainer) async {
        if let previous = activeServer, previous.id != server.id {
            await container.abortActiveVoiceCapture(for: previous.id, reason: "server_switched")
        }
        await container.hydrateSPKIPins(for: server.id, baseURL: server.baseURL)
        brandConfig = try? await container.offlineCacheStore.readBrand(for: server.id)
        orgMode = nil
        pendingApprovalsCount = 0
        activeChatConversationID = nil
        deepLinkedApprovalID = nil
        deepLinkedSpaceSlug = nil
        activeServer = server
        selectedTab = .hub
    }

    /// Clears revoked auth secrets (preserving SPKI pins if present) BEFORE selecting any
    /// remaining valid server or falling back cleanly to Onboarding.
    public func handleSessionExpired(using container: AppContainer) async {
        guard let endedServer = activeServer else { return }

        await container.abortAndPurgeVoiceCapture(for: endedServer.id, reason: "session_expired")

        if let existing = try? await container.credentialVault.readCredentials(for: endedServer.id),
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

        await transitionAfterServerEnded(endedServer, clearInMemorySPKIPins: false, using: container)
    }

    /// Full user-initiated logout: evicts in-memory SPKI pins for the logged-out server and
    /// transitions to any remaining authenticated workspace or Onboarding.
    public func handleLoggedOut(using container: AppContainer) async {
        guard let endedServer = activeServer else { return }
        await container.abortAndPurgeVoiceCapture(for: endedServer.id, reason: "logout")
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
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            deepLinkedApprovalID = nil
            deepLinkedSpaceSlug = nil
            selectedTab = .hub

        case let .chat(conversationID):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = conversationID ?? "default"

        case .approvals:
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            deepLinkedApprovalID = nil
            selectedTab = .approvals

        case let .approvalDetail(approvalID):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            deepLinkedApprovalID = approvalID
            selectedTab = .approvals

        case .spaces:
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            deepLinkedSpaceSlug = nil
            selectedTab = .spaces

        case let .spaceDetail(slug):
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            deepLinkedSpaceSlug = slug
            selectedTab = .spaces

        case .settings:
            guard activeServer != nil else { return }
            isAddingServer = false
            activeChatConversationID = nil
            selectedTab = .settings
        }
    }

    public func handleScenePhase(isActive: Bool, using container: AppContainer) async {
        await container.sseLifecycleController.setForeground(isActive)
    }

    /// Strictly sanitizes external URLs from `ui-manifest` / Tone IR callbacks before handing
    /// them to SwiftUI `openURL`. Rejects protocol-relative `//`, userinfo `@`, backslashes,
    /// control characters, path traversal (`..` raw or percent-encoded), and non-HTTPS schemes.
    public static func resolveExternalURL(serverBaseURL: String, candidate: String) -> URL? {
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
              let host = comps.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = comps.port, !(1...65_535).contains(port) {
            return nil
        }
        let origin: String
        if let port = comps.port, port != 443 {
            origin = "https://\(host):\(port)"
        } else {
            origin = "https://\(host)"
        }
        guard case let .valid(normalized) = SlotDegrader.validateUIEntryURL(trimmed, allowedEntryOrigins: [origin]) else {
            return nil
        }
        return URL(string: normalized)
    }

    // MARK: - Private Helpers

    private func transitionAfterServerEnded(
        _ endedServer: ServerProfile,
        clearInMemorySPKIPins: Bool,
        using container: AppContainer
    ) async {
        if clearInMemorySPKIPins {
            await container.evictSPKIPins(for: endedServer.id)
        }

        let profiles = (try? await container.offlineCacheStore.listServerProfiles()) ?? []
        var nextServer: ServerProfile?
        for candidate in profiles where candidate.id != endedServer.id {
            let creds = try? await container.credentialVault.readCredentials(for: candidate.id)
            if creds?.hasAuthSecret == true {
                nextServer = candidate
                break
            }
        }

        if let nextServer {
            try? await container.offlineCacheStore.setActiveServer(serverID: nextServer.id)
            await container.hydrateSPKIPins(for: nextServer.id, baseURL: nextServer.baseURL)
            brandConfig = try? await container.offlineCacheStore.readBrand(for: nextServer.id)
            activeServer = nextServer
        } else {
            brandConfig = nil
            activeServer = nil
        }

        orgMode = nil
        pendingApprovalsCount = 0
        isAddingServer = false
        activeChatConversationID = nil
        deepLinkedApprovalID = nil
        deepLinkedSpaceSlug = nil
        selectedTab = .hub
    }
}

/// Top-level SwiftUI root hosted by `App/FDBaseApp.swift`.
/// System `.onOpenURL` is handled once by `FDBaseApp` to avoid duplicate deep-link dispatch.
public struct FDBAppRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private let router: FDBAppShellRouter
    @State private var container: AppContainer
    @State private var onboardingViewModel: OnboardingViewModel

    public init(router: FDBAppShellRouter, container: AppContainer? = nil) {
        let resolvedContainer = container ?? AppContainer.live()
        self.router = router
        self._container = State(initialValue: resolvedContainer)
        self._onboardingViewModel = State(
            initialValue: OnboardingViewModel(
                apiClient: resolvedContainer.apiClient,
                credentialVault: resolvedContainer.credentialVault,
                offlineCacheStore: resolvedContainer.offlineCacheStore,
                oidcLauncher: resolvedContainer.oidcAuthenticator,
                spkiPinRegistrar: resolvedContainer.spkiPinningDelegate,
                diagnosticsService: resolvedContainer.diagnosticsService,
                pairURIValidator: { rawURI, allowLoopback in
                    switch PairCodeURIValidator.validate(rawURI, allowDebugLoopbackHTTP: allowLoopback) {
                    case let .valid(parsed):
                        return .valid(origin: parsed.origin, code: parsed.code, spkiPin: parsed.spkiPin)
                    case let .invalid(reason):
                        return .invalid(reason: reason.rawValue)
                    }
                },
                clientVersion: resolvedContainer.clientVersion,
                allowLoopbackHTTP: resolvedContainer.allowLoopbackHTTP,
                deviceName: resolvedContainer.deviceName,
                onAuthenticated: { profile in
                    router.handleAuthenticated(profile)
                }
            )
        )
    }

    public var body: some View {
        let toneTheme = ToneTheme(brandOverride: router.brandConfig?.palette?.toToneBrandOverride())

        rootContent
            .toneTheme(toneTheme)
            .preferredColorScheme(preferredColorScheme(for: router.themeMode))
            .task {
                await router.restoreSession(using: container)
                if let pending = router.activeDeepLink {
                    router.activeDeepLink = nil
                    await router.consumeDeepLink(pending, onboardingViewModel: onboardingViewModel)
                }
            }
            .onChange(of: router.activeDeepLink) { _, nextLink in
                guard !router.isRestoringSession, let nextLink else { return }
                router.activeDeepLink = nil
                Task {
                    await router.consumeDeepLink(nextLink, onboardingViewModel: onboardingViewModel)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                Task {
                    await router.handleScenePhase(isActive: newPhase == .active, using: container)
                }
            }
            .sheet(
                item: Binding(
                    get: { router.pendingCrashReport },
                    set: { next in
                        if next == nil {
                            Task { await router.discardPendingCrash(using: container) }
                        }
                    }
                )
            ) { report in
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
                .presentationDetents([.medium, .large])
            }
    }

    @ViewBuilder
    private var rootContent: some View {
        if router.isRestoringSession {
            RestoringCanvasView()
        } else if router.activeServer == nil || router.isAddingServer {
            OnboardingRootView(
                viewModel: onboardingViewModel,
                canNavigateBack: router.isAddingServer && router.activeServer != nil,
                onNavigateBack: {
                    router.isAddingServer = false
                }
            )
        } else if let server = router.activeServer {
            AuthenticatedShellView(
                server: server,
                router: router,
                container: container,
                onOpenDeepLinkURI: { uri in
                    if let parsed = FDBDeepLinkParser.parse(uri) {
                        Task {
                            await router.consumeDeepLink(parsed, onboardingViewModel: onboardingViewModel)
                        }
                    }
                },
                onOpenExternalCandidate: { candidate in
                    if let resolved = FDBAppShellRouter.resolveExternalURL(serverBaseURL: server.baseURL, candidate: candidate) {
                        openURL(resolved)
                    }
                }
            )
            .id(server.id)
        }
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

private struct AuthenticatedShellView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    let server: ServerProfile
    @Bindable var router: FDBAppShellRouter
    let container: AppContainer
    let onOpenDeepLinkURI: @MainActor (String) -> Void
    let onOpenExternalCandidate: @MainActor (String) -> Void

    @State private var hubViewModel: HubViewModel
    @State private var approvalsViewModel: ApprovalsViewModel
    @State private var spacesViewModel: SpacesViewModel
    @State private var settingsViewModel: SettingsViewModel

    init(
        server: ServerProfile,
        router: FDBAppShellRouter,
        container: AppContainer,
        onOpenDeepLinkURI: @escaping @MainActor (String) -> Void,
        onOpenExternalCandidate: @escaping @MainActor (String) -> Void
    ) {
        self.server = server
        self.router = router
        self.container = container
        self.onOpenDeepLinkURI = onOpenDeepLinkURI
        self.onOpenExternalCandidate = onOpenExternalCandidate

        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)
        let sessionExpiredHandler: @MainActor () -> Void = {
            Task { await router.handleSessionExpired(using: container) }
        }

        self._hubViewModel = State(
            initialValue: HubViewModel(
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
                    router.deepLinkedSpaceSlug = slug
                    router.selectedTab = .spaces
                },
                onOpenDeepLink: onOpenDeepLinkURI,
                onOpenExternalURL: onOpenExternalCandidate,
                onBrandUpdated: { brand in
                    router.brandConfig = brand
                },
                onPendingApprovalsCountChanged: { count in
                    router.updatePendingApprovalsCount(count)
                },
                onSessionExpired: sessionExpiredHandler,
                onOrgModeChanged: { mode in
                    router.updateOrgMode(mode)
                }
            )
        )

        self._approvalsViewModel = State(
            initialValue: ApprovalsViewModel(
                endpoint: endpoint,
                apiClient: container.apiClient,
                offlineCacheStore: container.offlineCacheStore,
                biometricAuth: container.biometricAuth,
                onPendingCountChanged: { count in
                    router.updatePendingApprovalsCount(count)
                },
                onSessionExpired: sessionExpiredHandler
            )
        )

        self._spacesViewModel = State(
            initialValue: SpacesViewModel(
                endpoint: endpoint,
                apiClient: container.apiClient,
                offlineCacheStore: container.offlineCacheStore,
                onOpenExternalURL: onOpenExternalCandidate,
                onSessionExpired: sessionExpiredHandler,
                onOpenDeepLink: onOpenDeepLinkURI
            )
        )

        self._settingsViewModel = State(
            initialValue: SettingsViewModel(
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
                    router.isAddingServer = true
                },
                onLoggedOut: {
                    Task { await router.handleLoggedOut(using: container) }
                },
                onSessionExpired: sessionExpiredHandler
            )
        )
    }

    var body: some View {
        if let conversationID = router.activeChatConversationID {
            ChatHostView(
                endpoint: ServerEndpoint(serverID: server.id, baseURL: server.baseURL),
                conversationID: conversationID,
                container: container,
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
        } else {
            VStack(spacing: 0) {
                Group {
                    switch router.selectedTab {
                    case .hub:
                        HubRootView(viewModel: hubViewModel)
                    case .approvals:
                        ApprovalsRootView(
                            viewModel: approvalsViewModel,
                            initialApprovalID: router.deepLinkedApprovalID,
                            onBackFromDeepLink: {
                                router.deepLinkedApprovalID = nil
                            }
                        )
                    case .spaces:
                        SpacesRootView(
                            viewModel: spacesViewModel,
                            initialSpaceSlug: router.deepLinkedSpaceSlug
                        )
                    case .settings:
                        SettingsRootView(viewModel: settingsViewModel)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                ToneTabBar(
                    items: tabItems,
                    selectedID: Binding(
                        get: { router.selectedTab.rawValue },
                        set: { newID in
                            if let nextTab = FDBMainTab(rawValue: newID) {
                                router.selectedTab = nextTab
                            }
                        }
                    )
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.bg.color(for: colorScheme))
        }
    }

    private var tabItems: [ToneTabItem] {
        router.visibleTabs.map { tab in
            ToneTabItem(
                id: tab.rawValue,
                title: tab.title,
                systemImage: tab.systemImage,
                badgeCount: tab == .approvals ? router.pendingApprovalsCount : 0
            )
        }
    }
}

private struct ChatHostView: View {
    @State private var viewModel: ChatViewModel
    let onNavigateBack: () -> Void

    init(
        endpoint: ServerEndpoint,
        conversationID: String,
        container: AppContainer,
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
                onOpenExternalURL: onOpenExternalURL
            )
        )
    }

    var body: some View {
        ChatRootView(
            viewModel: viewModel,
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
