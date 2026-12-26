import FDBCore
import FDBDiagnostics
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FDBSystemIntegrations
import FDBVoiceCapture
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Strictly non-secret appearance preference store persisting ONLY `ThemeMode.rawValue`
/// (`"system" | "light" | "dark"`) and public workspace `BrandConfig` palette metadata
/// for Zero-FOUC Frame-1 rendering. Never stores tokens, cookies, passwords, or pins.
public struct UserDefaultsThemePreferenceStore: ThemePreferenceStoreProtocol, Sendable {
    public static let defaultEntryName = "fdbase.appearance.mode"
    public static let lastBrandEntryName = "fdbase.appearance.brand.last"

    private let suiteName: String?
    private let entryName: String

    public init(
        suiteName: String? = nil,
        entryName: String = UserDefaultsThemePreferenceStore.defaultEntryName
    ) {
        self.suiteName = suiteName
        self.entryName = entryName
    }

    public func loadThemeModeSync() -> ThemeMode {
        let store = resolveStore()
        guard let raw = store.string(forKey: entryName),
              let mode = ThemeMode(rawValue: raw) else {
            return .system
        }
        return mode
    }

    public func loadThemeMode() async -> ThemeMode {
        loadThemeModeSync()
    }

    public func saveThemeMode(_ mode: ThemeMode) async {
        let store = resolveStore()
        store.set(mode.rawValue, forKey: entryName)
    }

    public func loadCachedBrandSync(for serverID: String?) -> BrandConfig? {
        let store = resolveStore()
        let entry = brandEntryName(for: serverID)
        if let data = store.data(forKey: entry),
           let decoded = try? JSONDecoder().decode(BrandConfig.self, from: data) {
            return decoded
        }
        if serverID != nil,
           let fallbackData = store.data(forKey: Self.lastBrandEntryName),
           let decoded = try? JSONDecoder().decode(BrandConfig.self, from: fallbackData) {
            return decoded
        }
        return nil
    }

    public func saveCachedBrandSync(_ brand: BrandConfig?, for serverID: String?) {
        let store = resolveStore()
        let scopedEntry = brandEntryName(for: serverID)
        if let brand, let encoded = try? JSONEncoder().encode(brand) {
            store.set(encoded, forKey: scopedEntry)
            store.set(encoded, forKey: Self.lastBrandEntryName)
        } else {
            store.removeObject(forKey: scopedEntry)
            if serverID == nil {
                store.removeObject(forKey: Self.lastBrandEntryName)
            }
        }
    }

    private func brandEntryName(for serverID: String?) -> String {
        guard let trimmed = serverID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return Self.lastBrandEntryName
        }
        return "fdbase.appearance.brand.\(trimmed)"
    }

    private func resolveStore() -> UserDefaults {
        if let suiteName, !suiteName.isEmpty, let custom = UserDefaults(suiteName: suiteName) {
            return custom
        }
        return .standard
    }
}

/// Composition root container wiring all Layer 1 infrastructure implementations and system
/// integrations (`CoreSpotlight`, `ActivityKit`, `AppIntents`) into Layer 3 vertical features.
@MainActor
public final class AppContainer {
    #if DEBUG
    public static let defaultAllowLoopbackHTTP = true
    #else
    public static let defaultAllowLoopbackHTTP = false
    #endif

    /// Lazily initialized process-level live container shared across iPadOS multi-window scenes,
    /// avoiding repeated infrastructure allocations inside SwiftUI `View.init`.
    public static let sharedLive: AppContainer = AppContainer.live()

    /// Lazily initialized hermetic container activated ONLY when launched with `--uitest-hermetic`.
    public static let sharedHermeticUITest: AppContainer = AppContainer.makeHermeticUITestContainer()

    public let credentialVault: any CredentialVaultProtocol
    public let spkiPinningDelegate: SPKIPinningDelegate
    public let unauthorizedCoordinator: UnauthorizedCoordinator
    public let networkPathObserver: (any NetworkPathObserving)?
    public let oidcAuthenticator: any OIDCAuthLauncherProtocol
    public let biometricAuth: any BiometricAuthProtocol
    public let logger: any SafeLoggerProtocol
    public let sseLifecycleController: SSELifecycleController
    public let apiClient: any FDBAPIClientProtocol
    public let sseClient: any FDBSSEClientProtocol
    public let offlineCacheStore: any OfflineCacheStoreProtocol
    public let themePreferenceStore: any ThemePreferenceStoreProtocol
    public let diagnosticsStore: DiagnosticsStore
    public let crashObserver: MetricKitCrashObserver
    public let diagnosticsService: any DiagnosticsServiceProtocol
    public let captureSyncClient: any CaptureSessionSyncClientProtocol
    public let voiceCaptureEngine: VoiceCaptureEngine
    public let voiceCaptureBaseDirectory: URL
    public let spotlightIndexer: any FDBSpotlightIndexing
    public let liveActivityController: any LiveActivityPublishing
    public let isHermeticUITest: Bool
    private var hasSeededHermeticFixture: Bool = false
    private let backgroundMaintenanceObserver: (@Sendable (String) async -> Void)?
    private var voiceCaptureEnginesByServer: [String: VoiceCaptureEngine] = [:]
    public let clientVersion: String
    public let allowLoopbackHTTP: Bool
    public let deviceName: String

    public init(
        credentialVault: any CredentialVaultProtocol,
        spkiPinningDelegate: SPKIPinningDelegate,
        unauthorizedCoordinator: UnauthorizedCoordinator = UnauthorizedCoordinator(),
        networkPathObserver: (any NetworkPathObserving)? = nil,
        oidcAuthenticator: any OIDCAuthLauncherProtocol,
        biometricAuth: any BiometricAuthProtocol,
        logger: any SafeLoggerProtocol,
        sseLifecycleController: SSELifecycleController,
        apiClient: any FDBAPIClientProtocol,
        sseClient: any FDBSSEClientProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        themePreferenceStore: any ThemePreferenceStoreProtocol,
        diagnosticsStore: DiagnosticsStore? = nil,
        crashObserver: MetricKitCrashObserver? = nil,
        diagnosticsService: (any DiagnosticsServiceProtocol)? = nil,
        captureSyncClient: (any CaptureSessionSyncClientProtocol)? = nil,
        voiceCaptureEngine: VoiceCaptureEngine? = nil,
        voiceCaptureBaseDirectory: URL = AtomicSegmentStore.defaultBaseDirectory(),
        spotlightIndexer: (any FDBSpotlightIndexing)? = nil,
        liveActivityController: (any LiveActivityPublishing)? = nil,
        isHermeticUITest: Bool = false,
        backgroundMaintenanceObserver: (@Sendable (String) async -> Void)? = nil,
        clientVersion: String = FDBVersion.current,
        allowLoopbackHTTP: Bool = AppContainer.defaultAllowLoopbackHTTP,
        deviceName: String? = nil
    ) {
        self.credentialVault = credentialVault
        self.spkiPinningDelegate = spkiPinningDelegate
        self.unauthorizedCoordinator = unauthorizedCoordinator
        self.networkPathObserver = networkPathObserver
        self.oidcAuthenticator = oidcAuthenticator
        self.biometricAuth = biometricAuth
        self.logger = logger
        self.sseLifecycleController = sseLifecycleController
        self.apiClient = apiClient
        self.sseClient = sseClient
        self.offlineCacheStore = offlineCacheStore
        self.themePreferenceStore = themePreferenceStore
        let resolvedDiagnosticsStore = diagnosticsStore ?? DiagnosticsStore()
        self.diagnosticsStore = resolvedDiagnosticsStore
        self.crashObserver = crashObserver ?? MetricKitCrashObserver(
            store: resolvedDiagnosticsStore,
            appVersion: clientVersion
        )
        if let diagnosticsService {
            self.diagnosticsService = diagnosticsService
        } else {
            let pinnedDiagnosticsSession = Self.makeIsolatedDiagnosticsURLSession(delegate: spkiPinningDelegate)
            let onlineProvider: (@Sendable () -> Bool)?
            if let observer = networkPathObserver {
                onlineProvider = { observer.isOnline }
            } else {
                onlineProvider = nil
            }
            self.diagnosticsService = DiagnosticsClient(
                store: resolvedDiagnosticsStore,
                session: pinnedDiagnosticsSession,
                isOnlineProvider: onlineProvider,
                appVersion: clientVersion
            )
        }
        let resolvedCaptureSyncClient = captureSyncClient ?? CaptureSessionSyncClient(
            credentialVault: credentialVault,
            urlSessionDelegate: spkiPinningDelegate,
            tlsErrorResolver: Self.makeTLSErrorResolver(pinningDelegate: spkiPinningDelegate),
            userAgent: FDBClientUserAgent.iOS(version: clientVersion)
        )
        self.captureSyncClient = resolvedCaptureSyncClient
        self.voiceCaptureBaseDirectory = voiceCaptureBaseDirectory
        let defaultScopedDir = AtomicSegmentStore.serverDirectory(
            for: "default",
            rootDirectory: voiceCaptureBaseDirectory
        )
        self.voiceCaptureEngine = voiceCaptureEngine ?? VoiceCaptureEngine(
            config: .production(),
            serverID: "default",
            segmentStore: AtomicSegmentStore(baseDirectory: defaultScopedDir),
            uploadQueue: OfflineSegmentUploadQueue(directory: defaultScopedDir),
            syncClient: resolvedCaptureSyncClient,
            liveTranscriber: OnDeviceSpeechTranscriber()
        )
        self.spotlightIndexer = spotlightIndexer ?? SystemSpotlightIndexer()
        self.liveActivityController = liveActivityController ?? SystemLiveActivityController()
        self.isHermeticUITest = isHermeticUITest
        self.backgroundMaintenanceObserver = backgroundMaintenanceObserver
        self.clientVersion = clientVersion
        self.allowLoopbackHTTP = allowLoopbackHTTP
        self.deviceName = deviceName ?? Self.resolvedDeviceName()

        if let urlAPIClient = apiClient as? URLSessionFDBAPIClient {
            let cacheRef = offlineCacheStore
            Task {
                await urlAPIClient.attachTokenRotationHandler { serverID in
                    guard let profiles = try? await cacheRef.listServerProfiles(),
                          let matched = profiles.first(where: { $0.id == serverID }) else {
                        return nil
                    }
                    return ServerEndpoint(serverID: matched.id, baseURL: matched.baseURL)
                }
            }
        }
    }

    /// Creates the live production container sharing a single `UnauthorizedCoordinator` (single-flight
    /// 401 token rotation across REST & SSE), a shared `SystemNetworkPathObserver`, SPKI-pinned isolated
    /// `DiagnosticsClient`, `SystemSpotlightIndexer`, and `SystemLiveActivityController`.
    public static func live(
        clientVersion: String = FDBVersion.current,
        allowLoopbackHTTP: Bool = AppContainer.defaultAllowLoopbackHTTP
    ) -> AppContainer {
        let logger = SafeLogger()
        let vault = KeychainStore()
        let pinningDelegate = SPKIPinningDelegate(credentialVault: vault)
        let unauthorizedCoordinator = UnauthorizedCoordinator()
        let lifecycleController = SSELifecycleController(isForeground: true)
        #if canImport(Network)
        let pathObserver: any NetworkPathObserving = SystemNetworkPathObserver()
        #else
        let pathObserver: (any NetworkPathObserving)? = nil
        #endif
        let oidc = OIDCAuthenticator(allowDebugLoopbackHTTP: allowLoopbackHTTP)
        let biometric = BiometricAuthHelper()
        let userAgent = FDBClientUserAgent.iOS(version: clientVersion)
        let apiClient = URLSessionFDBAPIClient(
            credentialVault: vault,
            pinningDelegate: pinningDelegate,
            unauthorizedCoordinator: unauthorizedCoordinator,
            userAgent: userAgent,
            clientVersion: clientVersion,
            logger: logger
        )
        let sseClient = URLSessionSSEClient(
            credentialVault: vault,
            pinningDelegate: pinningDelegate,
            unauthorizedCoordinator: unauthorizedCoordinator,
            lifecycleController: lifecycleController,
            pathObserver: pathObserver,
            userAgent: userAgent,
            clientVersion: clientVersion,
            logger: logger
        )
        let cacheStore = SQLiteOfflineCacheStore(baseDirectory: SQLiteOfflineCacheStore.defaultBaseDirectory())
        let themeStore = UserDefaultsThemePreferenceStore()
        let diagnosticsStore = DiagnosticsStore()
        let crashObserver = MetricKitCrashObserver(store: diagnosticsStore, appVersion: clientVersion)
        crashObserver.startObserving()

        let diagnosticsSession = makeIsolatedDiagnosticsURLSession(delegate: pinningDelegate)
        #if canImport(Network)
        let diagnosticsService = DiagnosticsClient(
            store: diagnosticsStore,
            session: diagnosticsSession,
            isOnlineProvider: { pathObserver.isOnline },
            appVersion: clientVersion
        )
        #else
        let diagnosticsService = DiagnosticsClient(
            store: diagnosticsStore,
            session: diagnosticsSession,
            appVersion: clientVersion
        )
        #endif

        return AppContainer(
            credentialVault: vault,
            spkiPinningDelegate: pinningDelegate,
            unauthorizedCoordinator: unauthorizedCoordinator,
            networkPathObserver: pathObserver,
            oidcAuthenticator: oidc,
            biometricAuth: biometric,
            logger: logger,
            sseLifecycleController: lifecycleController,
            apiClient: apiClient,
            sseClient: sseClient,
            offlineCacheStore: cacheStore,
            themePreferenceStore: themeStore,
            diagnosticsStore: diagnosticsStore,
            crashObserver: crashObserver,
            diagnosticsService: diagnosticsService,
            spotlightIndexer: SystemSpotlightIndexer(),
            liveActivityController: SystemLiveActivityController(),
            clientVersion: clientVersion,
            allowLoopbackHTTP: allowLoopbackHTTP
        )
    }

    /// Creates an isolated, zero-network, zero-Keychain-disk `--uitest-hermetic` container
    /// pre-wired with `"星核演示空间"` Hub, Chat, Approvals, Spaces, SQLite FTS5, and VoiceCapture fixtures.
    public static func makeHermeticUITestContainer(
        baseDirectory: URL? = nil,
        clientVersion: String = FDBVersion.current
    ) -> AppContainer {
        let rootDir = baseDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("fdbase_uitest_hermetic_\(UUID().uuidString)", isDirectory: true)
        let cacheDir = rootDir.appendingPathComponent("sqlite", isDirectory: true)
        let voiceDir = rootDir.appendingPathComponent("voice", isDirectory: true)
        let diagDir = rootDir.appendingPathComponent("diagnostics", isDirectory: true)

        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let pinning = SPKIPinningDelegate(credentialVault: vault)
        let unauthorized = UnauthorizedCoordinator()
        let lifecycle = SSELifecycleController(isForeground: true)
        let cacheStore = SQLiteOfflineCacheStore(baseDirectory: cacheDir)
        let themeStore = UserDefaultsThemePreferenceStore(
            suiteName: "com.fdbase.uitest.hermetic.\(UUID().uuidString)"
        )
        let diagStore = DiagnosticsStore(baseDirectory: diagDir)
        let diagService = DiagnosticsClient(
            store: diagStore,
            isOnlineProvider: { false },
            appVersion: clientVersion
        )
        let syncClient = HermeticCaptureSyncClient()
        let serverVoiceDir = AtomicSegmentStore.serverDirectory(
            for: HermeticUITestFixture.serverID,
            rootDirectory: voiceDir
        )
        let hermeticVoiceEngine = VoiceCaptureEngine(
            config: VoiceCaptureConfig(sampleRate: 16_000, segmentDurationSeconds: 10.0),
            serverID: HermeticUITestFixture.serverID,
            sessionConfigurator: HermeticVoiceSessionConfigurator(),
            audioInput: HermeticVoiceAudioInput(),
            segmentStore: AtomicSegmentStore(baseDirectory: serverVoiceDir),
            uploadQueue: OfflineSegmentUploadQueue(directory: serverVoiceDir),
            syncClient: syncClient
        )

        let container = AppContainer(
            credentialVault: vault,
            spkiPinningDelegate: pinning,
            unauthorizedCoordinator: unauthorized,
            oidcAuthenticator: HermeticOIDCLauncher(),
            biometricAuth: HermeticBiometricAuth(),
            logger: SafeLogger(),
            sseLifecycleController: lifecycle,
            apiClient: HermeticUITestAPIClient(),
            sseClient: HermeticUITestSSEClient(),
            offlineCacheStore: cacheStore,
            themePreferenceStore: themeStore,
            diagnosticsStore: diagStore,
            diagnosticsService: diagService,
            captureSyncClient: syncClient,
            voiceCaptureEngine: hermeticVoiceEngine,
            voiceCaptureBaseDirectory: voiceDir,
            spotlightIndexer: InMemorySpotlightIndexer(),
            liveActivityController: MockLiveActivityController(),
            isHermeticUITest: true,
            clientVersion: clientVersion,
            allowLoopbackHTTP: true,
            deviceName: "iPhone Hermetic"
        )
        container.registerVoiceCaptureEngine(hermeticVoiceEngine, for: HermeticUITestFixture.serverID)
        return container
    }

    /// Deterministically awaits attachment of the single-flight 401 token rotation handler on `URLSessionFDBAPIClient`.
    public func configureTokenRotationHandler() async {
        guard let urlAPIClient = apiClient as? URLSessionFDBAPIClient else { return }
        let cacheRef = offlineCacheStore
        await urlAPIClient.attachTokenRotationHandler { serverID in
            guard let profiles = try? await cacheRef.listServerProfiles(),
                  let matched = profiles.first(where: { $0.id == serverID }) else {
                return nil
            }
            return ServerEndpoint(serverID: matched.id, baseURL: matched.baseURL)
        }
    }

    /// Seeds the pre-authenticated `"星核演示空间"` fixture once when `isHermeticUITest == true`.
    public func seedHermeticFixtureIfNeeded() async {
        guard isHermeticUITest, !hasSeededHermeticFixture else { return }
        hasSeededHermeticFixture = true

        let server = HermeticUITestFixture.demoServer
        try? await offlineCacheStore.upsertServerProfile(server)
        try? await offlineCacheStore.setActiveServer(serverID: server.id)
        try? await credentialVault.saveCredentials(
            ServerCredentials(
                bearerToken: "fdb_hermetic_demo_token",
                sessionID: "sess_hermetic_01"
            ),
            for: server.id
        )
        try? await offlineCacheStore.cacheBrand(
            HermeticUITestFixture.demoBootstrap.brand,
            etag: "W/\"hermetic-brand\"",
            for: server.id
        )
        try? await offlineCacheStore.cacheSpaces([HermeticUITestFixture.demoSpace], for: server.id)
        try? await offlineCacheStore.cacheConversations([HermeticUITestFixture.demoConversation], for: server.id)
        try? await offlineCacheStore.cacheMessages(
            HermeticUITestFixture.demoMessages,
            conversationID: HermeticUITestFixture.conversationID,
            for: server.id
        )
        try? await offlineCacheStore.cacheApprovals([HermeticUITestFixture.demoApproval], for: server.id)
        themePreferenceStore.saveCachedBrandSync(HermeticUITestFixture.demoBootstrap.brand, for: server.id)
        await indexWorkspaceInSpotlight(server: server, workspaceDisplayName: server.name)
    }

    /// Runs SQLite WAL truncation checkpointing and 64 MiB disk quota eviction on background transition.
    public func performBackgroundMaintenance(for serverID: String) async {
        if let sqlStore = offlineCacheStore as? SQLiteOfflineCacheStore {
            try? await sqlStore.checkpointWAL(for: serverID, truncate: true)
            _ = try? await sqlStore.enforceDiskQuota(for: serverID)
        }
        if let backgroundMaintenanceObserver {
            await backgroundMaintenanceObserver(serverID)
        }
    }

    /// Executes sub-millisecond local SQLite FTS5 search (`searchOffline`) for the `⌘K` Command Palette,
    /// falling back gracefully to cached entities for custom mock stores.
    public func searchOfflineWorkspace(
        serverID: String,
        query: String,
        limit: Int = 20
    ) async -> [OfflineSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let sqlStore = offlineCacheStore as? SQLiteOfflineCacheStore {
            return (try? await sqlStore.searchOffline(for: serverID, query: trimmed, limit: limit)) ?? []
        }

        var hits: [OfflineSearchHit] = []
        let spaces = (try? await offlineCacheStore.readSpaces(for: serverID)) ?? []
        for space in spaces where space.name.localizedCaseInsensitiveContains(trimmed)
            || space.slug.localizedCaseInsensitiveContains(trimmed) {
            hits.append(
                OfflineSearchHit(
                    entityKind: .space,
                    entityID: space.id,
                    spaceSlug: space.slug,
                    title: space.name,
                    snippet: space.description ?? space.slug,
                    score: 1.0
                )
            )
        }

        let conversations = (try? await offlineCacheStore.readConversations(for: serverID)) ?? []
        for conv in conversations where conv.title.localizedCaseInsensitiveContains(trimmed)
            || (conv.lastMessagePreview?.localizedCaseInsensitiveContains(trimmed) == true) {
            hits.append(
                OfflineSearchHit(
                    entityKind: .conversation,
                    entityID: conv.id,
                    spaceSlug: conv.spaceSlug,
                    title: conv.title,
                    snippet: conv.lastMessagePreview ?? "",
                    score: 0.9
                )
            )
        }

        let approvals = (try? await offlineCacheStore.readApprovals(for: serverID)) ?? []
        for approval in approvals where approval.title.localizedCaseInsensitiveContains(trimmed)
            || approval.contextSummary.localizedCaseInsensitiveContains(trimmed) {
            hits.append(
                OfflineSearchHit(
                    entityKind: .approval,
                    entityID: approval.id,
                    spaceSlug: approval.spaceSlug,
                    title: approval.title,
                    snippet: approval.contextSummary,
                    score: 0.85
                )
            )
        }

        return Array(hits.prefix(max(1, limit)))
    }

    /// Indexes a workspace's cached conversations & spaces in CoreSpotlight under `com.fdbase.ios.server.<serverID>`.
    public func indexWorkspaceInSpotlight(
        server: ServerProfile,
        workspaceDisplayName: String? = nil
    ) async {
        let conversations = (try? await offlineCacheStore.readConversations(for: server.id)) ?? []
        let spaces = (try? await offlineCacheStore.readSpaces(for: server.id)) ?? []
        let resolvedName: String
        if let display = workspaceDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !display.isEmpty {
            resolvedName = display
        } else {
            resolvedName = server.name
        }
        try? await spotlightIndexer.indexWorkspaceContent(
            serverID: server.id,
            workspaceName: resolvedName,
            conversations: conversations,
            spaces: spaces
        )
    }

    /// Permanently wipes both session secrets (`fdbase.session.<id>`) and TLS trust pins (`fdbase.trust.<id>`)
    /// when a workspace is explicitly signed out and removed.
    public func deleteServerCredentialsCompletely(for serverID: String) async {
        if let keychain = credentialVault as? KeychainStore {
            try? await keychain.deleteServerCompletely(serverID)
        } else {
            try? await credentialVault.clearServer(serverID)
        }
        await unauthorizedCoordinator.resetServer(serverID)
        await evictSPKIPins(for: serverID)
    }

    /// Hydrates saved SPKI pins from Keychain into `SPKIPinningDelegate` using RFC 3986
    /// bracket-stripped IPv6/IPv4 canonical hostnames so lookup matches `protectionSpace.host`.
    public func hydrateSPKIPins(for serverID: String, baseURL: String) async {
        guard let rawHost = URLComponents(string: baseURL)?.host,
              !rawHost.isEmpty else {
            return
        }
        let canonicalHost = FDBDeepLinkParser.canonicalizeHost(rawHost)
        guard !canonicalHost.isEmpty else { return }
        try? await spkiPinningDelegate.hydratePinsFromVault(serverID: serverID, host: canonicalHost)
    }

    public func evictSPKIPins(for serverID: String) async {
        try? await spkiPinningDelegate.clearPins(for: serverID)
    }

    /// Returns a per-server physically isolated ``VoiceCaptureEngine`` backed by
    /// `AtomicSegmentStore.serverDirectory(for:rootDirectory:)`.
    public func voiceCaptureEngine(for serverID: String) -> VoiceCaptureEngine {
        if let existing = voiceCaptureEnginesByServer[serverID] {
            return existing
        }
        let serverDir = AtomicSegmentStore.serverDirectory(
            for: serverID,
            rootDirectory: voiceCaptureBaseDirectory
        )
        let prodConfig = VoiceCaptureConfig.production()
        let engine = VoiceCaptureEngine(
            config: prodConfig,
            serverID: serverID,
            segmentStore: AtomicSegmentStore(baseDirectory: serverDir),
            uploadQueue: OfflineSegmentUploadQueue(
                directory: serverDir,
                baseRetryDelaySeconds: prodConfig.baseRetryDelaySeconds,
                maxRetryDelaySeconds: prodConfig.maxRetryDelaySeconds,
                maxAttempts: prodConfig.maxUploadAttempts
            ),
            syncClient: captureSyncClient,
            liveTranscriber: OnDeviceSpeechTranscriber()
        )
        voiceCaptureEnginesByServer[serverID] = engine
        return engine
    }

    /// Registers a custom/test ``VoiceCaptureEngine`` under `serverID` for lifecycle management.
    public func registerVoiceCaptureEngine(_ engine: VoiceCaptureEngine, for serverID: String) {
        voiceCaptureEnginesByServer[serverID] = engine
    }

    /// Aborts any active recording bound to `serverID` without deleting isolated offline storage
    /// (used when switching between still-authenticated servers).
    public func abortActiveVoiceCapture(for serverID: String, reason: String = "server_switched") async {
        if let scopedEngine = voiceCaptureEnginesByServer[serverID] {
            await scopedEngine.abortCapture(reason: reason)
        }
        if await voiceCaptureEngine.activeServerID() == serverID {
            await voiceCaptureEngine.abortCapture(reason: reason)
        }
        await liveActivityController.syncVoiceCaptureActivity(
            serverID: serverID,
            workspaceName: "",
            state: nil
        )
    }

    /// Aborts active microphone capture for `serverID` first and then physically wipes the
    /// server's isolated WAV segments and offline upload queue on logout / session invalidation.
    public func abortAndPurgeVoiceCapture(for serverID: String, reason: String = "logout") async {
        if let scopedEngine = voiceCaptureEnginesByServer.removeValue(forKey: serverID) {
            await scopedEngine.abortAndPurgeStorage(reason: reason)
        }
        if await voiceCaptureEngine.activeServerID() == serverID {
            await voiceCaptureEngine.abortCapture(reason: reason)
        }
        AtomicSegmentStore.purgeServerDirectory(for: serverID, rootDirectory: voiceCaptureBaseDirectory)
        await liveActivityController.syncVoiceCaptureActivity(
            serverID: serverID,
            workspaceName: "",
            state: nil
        )
    }

    private nonisolated static func makeIsolatedDiagnosticsURLSession(
        delegate: SPKIPinningDelegate
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    private nonisolated static func makeTLSErrorResolver(
        pinningDelegate: SPKIPinningDelegate
    ) -> TLSErrorResolver {
        { host in
            guard let pinningError = pinningDelegate.consumeLastTLSError(forHost: host) else {
                return nil
            }
            switch pinningError {
            case let .pinMismatch(info):
                let expectedJoined = info.expectedPins.sorted().joined(separator: ",")
                return .spkiPinMismatch(
                    expected: expectedJoined.isEmpty ? nil : expectedJoined,
                    actual: info.actualSPKISHA256
                )
            case let .untrustedCertificate(info):
                return .tlsError(
                    detail: "untrusted_certificate host=\(info.host) subject=\(info.subject) spki=\(info.spkiSHA256)"
                )
            case let .expiredOrNotYetValid(certHost, pin):
                return .tlsError(detail: "certificate_validity_window host=\(certHost) spki=\(pin)")
            case let .emptyCertificateChain(certHost):
                return .tlsError(detail: "empty_certificate_chain host=\(certHost)")
            case .invalidCertificateDER:
                return .tlsError(detail: "invalid_certificate_der")
            }
        }
    }

    private static func resolvedDeviceName() -> String {
        #if canImport(UIKit)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iOS" : name
        #else
        return "macOS"
        #endif
    }
}
