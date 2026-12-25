import FDBCore
import Foundation
import os
import Security

/// Low-level Keychain persistence backend injected into ``KeychainStore`` so
/// production uses Apple Keychain Services while unit tests run deterministically
/// in-memory without macOS Keychain entitlement prompts.
public protocol KeychainBackendProtocol: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(_ data: Data, service: String, account: String) throws
    func delete(service: String, account: String) throws
}

public enum KeychainError: Error, Sendable, Equatable, Hashable {
    case invalidServerID
    case osStatus(Int32)
    case unexpectedPayloadType
}

/// Production Apple Security framework backend backed by Keychain Services.
/// Always pins items to `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// and explicitly disables iCloud synchronization (`kSecAttrSynchronizable = false`).
public struct SystemKeychainBackend: KeychainBackendProtocol, Sendable {
    private let accessGroup: String?

    public init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    public func read(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.osStatus(status)
        }
        guard let data = result as? Data else {
            throw KeychainError.unexpectedPayloadType
        }
        return data
    }

    public func write(_ data: Data, service: String, account: String) throws {
        var addQuery = baseQuery(service: service, account: account)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecDuplicateItem {
            let matchQuery = baseQuery(service: service, account: account)
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(
                matchQuery as CFDictionary,
                attributesToUpdate as CFDictionary
            )
            guard updateStatus == errSecSuccess else {
                throw KeychainError.osStatus(updateStatus)
            }
            return
        }
        throw KeychainError.osStatus(addStatus)
    }

    public func delete(service: String, account: String) throws {
        let query = baseQuery(service: service, account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.osStatus(status)
        }
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}

/// Deterministic, thread-safe in-memory backend for unit and CI Swift Testing.
public final class InMemoryKeychainBackend: KeychainBackendProtocol, Sendable {
    private let storage = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    public init() {}

    public func read(service: String, account: String) throws -> Data? {
        storage.withLock { $0[Self.compositeKey(service: service, account: account)] }
    }

    public func write(_ data: Data, service: String, account: String) throws {
        storage.withLock { $0[Self.compositeKey(service: service, account: account)] = data }
    }

    public func delete(service: String, account: String) throws {
        _ = storage.withLock { $0.removeValue(forKey: Self.compositeKey(service: service, account: account)) }
    }

    public func rawCount() -> Int {
        storage.withLock { $0.count }
    }

    private static func compositeKey(service: String, account: String) -> String {
        "\(service)::\(account)"
    }
}

/// Hardware-backed per-server credential vault isolating every server under
/// `fdbase.server.<serverID>`. Corrupted payloads are wiped cleanly and return `nil`.
public actor KeychainStore: CredentialVaultProtocol {
    public static let defaultService = "com.fdbase.mobile.credentials"

    private let backend: any KeychainBackendProtocol
    private let service: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        backend: any KeychainBackendProtocol = SystemKeychainBackend(),
        service: String = KeychainStore.defaultService
    ) {
        self.backend = backend
        self.service = service
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys]
        self.encoder = jsonEncoder
        self.decoder = JSONDecoder()
    }

    public static func accountName(for serverID: String) throws -> String {
        let trimmed = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KeychainError.invalidServerID
        }
        return "fdbase.server.\(trimmed)"
    }

    public func saveCredentials(_ credentials: ServerCredentials, for serverID: String) async throws {
        let account = try Self.accountName(for: serverID)
        let data = try encoder.encode(credentials)
        try backend.write(data, service: service, account: account)
    }

    public func readCredentials(for serverID: String) async throws -> ServerCredentials? {
        let account = try Self.accountName(for: serverID)
        guard let data = try backend.read(service: service, account: account) else {
            return nil
        }
        do {
            return try decoder.decode(ServerCredentials.self, from: data)
        } catch {
            // Wipe corrupted payloads safely so recovery never loops or crashes.
            try? backend.delete(service: service, account: account)
            return nil
        }
    }

    public func saveBearerToken(_ token: String, for serverID: String) async throws {
        let existing = try await readCredentials(for: serverID) ?? ServerCredentials()
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = ServerCredentials(
            bearerToken: cleaned.isEmpty ? nil : cleaned,
            sessionCookie: existing.sessionCookie,
            refreshHint: existing.refreshHint,
            sessionID: existing.sessionID,
            tokenExpiresAt: existing.tokenExpiresAt,
            spkiPins: existing.spkiPins
        )
        try await saveCredentials(updated, for: serverID)
    }

    public func readBearerToken(for serverID: String) async throws -> String? {
        try await readCredentials(for: serverID)?.bearerToken
    }

    public func saveSessionCookie(_ cookie: String, for serverID: String) async throws {
        let existing = try await readCredentials(for: serverID) ?? ServerCredentials()
        let cleaned = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = ServerCredentials(
            bearerToken: existing.bearerToken,
            sessionCookie: cleaned.isEmpty ? nil : cleaned,
            refreshHint: existing.refreshHint,
            sessionID: existing.sessionID,
            tokenExpiresAt: existing.tokenExpiresAt,
            spkiPins: existing.spkiPins
        )
        try await saveCredentials(updated, for: serverID)
    }

    public func readSessionCookie(for serverID: String) async throws -> String? {
        try await readCredentials(for: serverID)?.sessionCookie
    }

    public func saveSPKIPins(_ pins: Set<String>, for serverID: String) async throws {
        let existing = try await readCredentials(for: serverID) ?? ServerCredentials()
        let normalized = Set(
            pins.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let updated = ServerCredentials(
            bearerToken: existing.bearerToken,
            sessionCookie: existing.sessionCookie,
            refreshHint: existing.refreshHint,
            sessionID: existing.sessionID,
            tokenExpiresAt: existing.tokenExpiresAt,
            spkiPins: normalized
        )
        try await saveCredentials(updated, for: serverID)
    }

    public func readSPKIPins(for serverID: String) async throws -> Set<String> {
        try await readCredentials(for: serverID)?.spkiPins ?? []
    }

    public func clearServer(_ serverID: String) async throws {
        let account = try Self.accountName(for: serverID)
        try backend.delete(service: service, account: account)
    }
}
