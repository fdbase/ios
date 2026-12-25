import FDBCore
import FDBDiagnostics
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FDBVoiceCapture
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Strictly non-secret appearance preference store persisting ONLY `ThemeMode.rawValue`
/// (`"system" | "light" | "dark"`). Never stores tokens, cookies, passwords, or pins.
public struct UserDefaultsThemePreferenceStore: ThemePreferenceStoreProtocol, Sendable {
    public static let defaultEntryName = "fdbase.appearance.mode"

    private let suiteName: String?
    private let entryName: String

    public init(
        suiteName: String? = nil,
        entryName: String = UserDefaultsThemePreferenceStore.defaultEntryName
    ) {
        self.suiteName = suiteName
        self.entryName = entryName
    }

    public func loadThemeMode() async -> ThemeMode {
        let store = resolveStore()
        guard let raw = store.string(forKey: entryName),
              let mode = ThemeMode(rawValue: raw) else {
            return .system
        }
        return mode
    }

    public func saveThemeMode(_ mode: ThemeMode) async {
        let store = resolveStore()
        store.set(mode.rawValue, forKey: entryName)
    }

    private func resolveStore() -> UserDefaults {
        if let suiteName, !suiteName.isEmpty, let custom = UserDefaults(suiteName: suiteName) {
            return custom
        }
        return .standard
    }
}

/// Composition root container wiring all Layer 1 infrastructure implementations into the
/// protocol boundaries consumed by Layer 3 vertical features.
@MainActor
public final class AppContainer {
    #if DEBUG
    public static let defaultAllowLoopbackHTTP = true
    #else
    public static let defaultAllowLoopbackHTTP = false
    #endif

    public let credentialVault: any CredentialVaultProtocol
    public let spkiPinningDelegate: SPKIPinningDelegate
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
    private var voiceCaptureEnginesByServer: [String: VoiceCaptureEngine] = [:]
    public let clientVersion: String
    public let allowLoopbackHTTP: Bool
    public let deviceName: String

    public init(
        credentialVault: any CredentialVaultProtocol,
        spkiPinningDelegate: SPKIPinningDelegate,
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
        clientVersion: String = "0.1.0",
        allowLoopbackHTTP: Bool = AppContainer.defaultAllowLoopbackHTTP,
        deviceName: String? = nil
    ) {
        self.credentialVault = credentialVault
        self.spkiPinningDelegate = spkiPinningDelegate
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
        self.diagnosticsService = diagnosticsService ?? DiagnosticsClient(
            store: resolvedDiagnosticsStore,
            appVersion: clientVersion
        )
        let resolvedCaptureSyncClient = captureSyncClient ?? CaptureSessionSyncClient(
            credentialVault: credentialVault,
            urlSessionDelegate: spkiPinningDelegate
        )
        self.captureSyncClient = resolvedCaptureSyncClient
        self.voiceCaptureBaseDirectory = voiceCaptureBaseDirectory
        self.voiceCaptureEngine = voiceCaptureEngine ?? VoiceCaptureEngine(
            config: .production(),
            segmentStore: AtomicSegmentStore(baseDirectory: voiceCaptureBaseDirectory),
            uploadQueue: OfflineSegmentUploadQueue(directory: voiceCaptureBaseDirectory),
            syncClient: resolvedCaptureSyncClient
        )
        self.clientVersion = clientVersion
        self.allowLoopbackHTTP = allowLoopbackHTTP
        self.deviceName = deviceName ?? Self.resolvedDeviceName()
    }

    /// Creates the live production container backed by Apple Keychain, SPKI pinning,
    /// `ASWebAuthenticationSession`, `LAContext`, `OSLog`, `URLSession`, and SQLite WAL.
    public static func live(
        clientVersion: String = "0.1.0",
        allowLoopbackHTTP: Bool = AppContainer.defaultAllowLoopbackHTTP
    ) -> AppContainer {
        let logger = SafeLogger()
        let vault = KeychainStore()
        let pinningDelegate = SPKIPinningDelegate(credentialVault: vault)
        let lifecycleController = SSELifecycleController(isForeground: true)
        let oidc = OIDCAuthenticator(allowDebugLoopbackHTTP: allowLoopbackHTTP)
        let biometric = BiometricAuthHelper()
        let apiClient = URLSessionFDBAPIClient(
            credentialVault: vault,
            pinningDelegate: pinningDelegate,
            logger: logger
        )
        let sseClient = URLSessionSSEClient(
            credentialVault: vault,
            pinningDelegate: pinningDelegate,
            lifecycleController: lifecycleController,
            logger: logger
        )
        let cacheStore = SQLiteOfflineCacheStore(baseDirectory: SQLiteOfflineCacheStore.defaultBaseDirectory())
        let themeStore = UserDefaultsThemePreferenceStore()
        let diagnosticsStore = DiagnosticsStore()
        let crashObserver = MetricKitCrashObserver(store: diagnosticsStore, appVersion: clientVersion)
        crashObserver.startObserving()
        let diagnosticsService = DiagnosticsClient(store: diagnosticsStore, appVersion: clientVersion)

        return AppContainer(
            credentialVault: vault,
            spkiPinningDelegate: pinningDelegate,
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
            clientVersion: clientVersion,
            allowLoopbackHTTP: allowLoopbackHTTP
        )
    }

    public func hydrateSPKIPins(for serverID: String, baseURL: String) async {
        guard let host = URLComponents(string: baseURL)?.host?.lowercased(), !host.isEmpty else {
            return
        }
        try? await spkiPinningDelegate.hydratePinsFromVault(serverID: serverID, host: host)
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
        let engine = VoiceCaptureEngine(
            config: .production(),
            segmentStore: AtomicSegmentStore(baseDirectory: serverDir),
            uploadQueue: OfflineSegmentUploadQueue(
                directory: serverDir,
                baseRetryDelaySeconds: VoiceCaptureConfig.production().baseRetryDelaySeconds,
                maxRetryDelaySeconds: VoiceCaptureConfig.production().maxRetryDelaySeconds,
                maxAttempts: VoiceCaptureConfig.production().maxUploadAttempts
            ),
            syncClient: captureSyncClient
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
