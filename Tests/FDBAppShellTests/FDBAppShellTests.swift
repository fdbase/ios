import FDBAppShell
import FDBCore
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FeatureOnboarding
import Foundation
import Testing

@MainActor
private func makeTestContainer(
    tempDirName: String
) -> (AppContainer, KeychainStore, SPKIPinningDelegate, SQLiteOfflineCacheStore, UserDefaultsThemePreferenceStore) {
    let vault = KeychainStore(backend: InMemoryKeychainBackend())
    let pinning = SPKIPinningDelegate(credentialVault: vault)
    let lifecycle = SSELifecycleController(isForeground: true)
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fdbase_shell_tests_\(tempDirName)_\(UUID().uuidString)", isDirectory: true)
    let cacheStore = SQLiteOfflineCacheStore(baseDirectory: tempDir)
    let themeStore = UserDefaultsThemePreferenceStore(suiteName: "com.fdbase.tests.\(UUID().uuidString)")
    let apiClient = URLSessionFDBAPIClient(credentialVault: vault, pinningDelegate: pinning)
    let sseClient = URLSessionSSEClient(
        credentialVault: vault,
        pinningDelegate: pinning,
        lifecycleController: lifecycle
    )

    let container = AppContainer(
        credentialVault: vault,
        spkiPinningDelegate: pinning,
        oidcAuthenticator: OIDCAuthenticator(allowDebugLoopbackHTTP: true),
        biometricAuth: BiometricAuthHelper(),
        logger: SafeLogger(),
        sseLifecycleController: lifecycle,
        apiClient: apiClient,
        sseClient: sseClient,
        offlineCacheStore: cacheStore,
        themePreferenceStore: themeStore
    )
    return (container, vault, pinning, cacheStore, themeStore)
}

@Suite("FDBAppShell Router & Lifecycle")
struct FDBAppShellTests {
    @MainActor
    @Test("Routes valid fdb:// deep links and ignores malformed links")
    func routesIncomingDeepLinks() throws {
        let router = FDBAppShellRouter()
        let hubURL = try #require(URL(string: "fdb://hub"))
        #expect(router.handleIncomingURL(hubURL) == true)
        #expect(router.activeDeepLink == .hub)

        let invalidURL = try #require(URL(string: "https://example.com"))
        #expect(router.handleIncomingURL(invalidURL) == false)
        #expect(router.activeDeepLink == .hub)
    }

    @MainActor
    @Test("Session expiration clears revoked auth secrets while preserving SPKI pins and falls back cleanly")
    func sessionExpiredPreservesSPKIPinsAndSelectsValidFallback() async throws {
        let (container, vault, pinning, cache, _) = makeTestContainer(tempDirName: "session_expired")
        defer { Task { await cache.closeAll() } }

        let serverA = ServerProfile(id: "srv_a", name: "工作区 A", baseURL: "https://a.example.com", isActive: true)
        let serverB = ServerProfile(id: "srv_b", name: "工作区 B", baseURL: "https://b.example.com", isActive: false)
        let pinA = "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let pinB = "sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="

        try await cache.upsertServerProfile(serverA)
        try await cache.upsertServerProfile(serverB)
        try await cache.cacheBrand(BrandConfig(brandName: "OrgB", brandNameZh: "组织 B"), etag: nil, for: serverB.id)

        try await vault.saveCredentials(
            ServerCredentials(bearerToken: "fdb_a_expired", sessionCookie: "fdbase_session=a", spkiPins: [pinA]),
            for: serverA.id
        )
        try await vault.saveCredentials(
            ServerCredentials(bearerToken: "fdb_b_valid", spkiPins: [pinB]),
            for: serverB.id
        )

        let router = FDBAppShellRouter()
        await router.restoreSession(using: container)
        #expect(router.activeServer?.id == serverA.id)
        #expect(pinning.approvedPins(forHost: "a.example.com") == [pinA])

        router.pendingApprovalsCount = 5
        await router.handleSessionExpired(using: container)

        // Revoked server A MUST have auth secrets wiped while preserving SPKI pins
        let credsA = try await vault.readCredentials(for: serverA.id)
        #expect(credsA?.bearerToken == nil)
        #expect(credsA?.sessionCookie == nil)
        #expect(credsA?.spkiPins == [pinA])

        // Router transitions to remaining valid server B, hydrates B's pins & brand, resets badge
        #expect(router.activeServer?.id == serverB.id)
        #expect(router.brandConfig?.brandNameZh == "组织 B")
        #expect(router.pendingApprovalsCount == 0)
        #expect(pinning.approvedPins(forHost: "b.example.com") == [pinB])

        // Full logout on server B evicts in-memory SPKI pins and falls back to Onboarding
        try await vault.clearServer(serverB.id)
        try await cache.removeServerProfile(serverID: serverB.id)
        await router.handleLoggedOut(using: container)

        #expect(router.activeServer == nil)
        #expect(pinning.approvedPins(forHost: "b.example.com").isEmpty)
    }

    @MainActor
    @Test("ScenePhase foreground/background controls SSELifecycleController and unsolicited auth callback is ignored")
    func scenePhaseAndOIDCGuard() async {
        let (container, _, _, cache, themeStore) = makeTestContainer(tempDirName: "scene_oidc")
        defer { Task { await cache.closeAll() } }

        let router = FDBAppShellRouter()

        // Theme store persists only non-secret ThemeMode
        await themeStore.saveThemeMode(.dark)
        await router.restoreSession(using: container)
        #expect(router.themeMode == .dark)

        // ScenePhase transitions pause & resume SSELifecycleController
        await router.handleScenePhase(isActive: false, using: container)
        #expect(await container.sseLifecycleController.isForeground == false)

        await router.handleScenePhase(isActive: true, using: container)
        #expect(await container.sseLifecycleController.isForeground == true)

        // Unsolicited fdb://auth/callback MUST NOT trigger adding server when no pending OIDC session
        let onboardingVM = OnboardingViewModel(
            apiClient: container.apiClient,
            credentialVault: container.credentialVault,
            offlineCacheStore: container.offlineCacheStore
        )
        router.activeServer = ServerProfile(id: "srv_1", name: "工作区", baseURL: "https://team.example.com", isActive: true)
        await router.consumeDeepLink(.authCallback(code: "evil", state: "x", error: nil), onboardingViewModel: onboardingVM)
        #expect(router.isAddingServer == false)
    }

    @MainActor
    @Test("resolveExternalURL blocks protocol-relative, userinfo, traversal, backslash, control chars & non-HTTPS URLs while allowing valid URLs")
    func resolveExternalURLSanitization() {
        let base = "https://workspace.example.com"

        // Malicious inputs MUST be rejected
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "//evil.com/phish") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://user:pass@evil.com/path") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://trusted.example.com@evil.com/path") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://workspace.example.com/a/../secret") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://workspace.example.com/%2e%2e/secret") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "/api/v1/../../etc/passwd") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://workspace.example.com/a\\b") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://workspace.example.com/a\nb") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "http://workspace.example.com/insecure") == nil)
        #expect(FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "javascript:alert(1)") == nil)

        // Valid HTTPS and single-slash relative paths MUST pass
        #expect(
            FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "https://docs.example.com/guide?tab=1")?.absoluteString
                == "https://docs.example.com/guide?tab=1"
        )
        #expect(
            FDBAppShellRouter.resolveExternalURL(serverBaseURL: base, candidate: "/api/v1/ext/office/editor")?.absoluteString
                == "https://workspace.example.com/api/v1/ext/office/editor"
        )
    }

    @MainActor
    @Test("Personal mode (org.mode == opc) hides approvals tab when pendingApprovals == 0 and surfaces automatically when approvals arrive or upgraded to enterprise")
    func personalModeApprovalsTabVisibility() {
        let router = FDBAppShellRouter()

        // Default / enterprise mode shows all 4 tabs
        #expect(router.shouldShowApprovalsTab == true)
        #expect(router.visibleTabs == [.hub, .approvals, .spaces, .settings])

        // Switching to opc with 0 pending approvals hides approvals tab and falls back from .approvals to .hub
        router.selectedTab = .approvals
        router.updateOrgMode("opc")
        router.updatePendingApprovalsCount(0)
        #expect(router.isPersonalMode == true)
        #expect(router.shouldShowApprovalsTab == false)
        #expect(router.visibleTabs == [.hub, .spaces, .settings])
        #expect(router.selectedTab == .hub)

        // Pending approvals > 0 in opc mode automatically reveals approvals tab
        router.updatePendingApprovalsCount(1)
        #expect(router.shouldShowApprovalsTab == true)
        #expect(router.visibleTabs == [.hub, .approvals, .spaces, .settings])

        // Clearing approvals back to 0 in opc mode hides approvals tab again
        router.selectedTab = .approvals
        router.updatePendingApprovalsCount(0)
        #expect(router.shouldShowApprovalsTab == false)
        #expect(router.selectedTab == .hub)

        // Upgrading to enterprise keeps approvals tab visible even at 0 pending
        router.updateOrgMode("enterprise")
        #expect(router.isPersonalMode == false)
        #expect(router.shouldShowApprovalsTab == true)
        #expect(router.visibleTabs == [.hub, .approvals, .spaces, .settings])
    }
}
