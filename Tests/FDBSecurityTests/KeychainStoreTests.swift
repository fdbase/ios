import FDBCore
import FDBSecurity
import Foundation
import Testing

@Suite("KeychainStore")
struct KeychainStoreTests {
    @Test("Round-trips full ServerCredentials and preserves partial field updates")
    func roundTripAndPartialUpdates() async throws {
        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend)

        let initial = ServerCredentials(
            bearerToken: "fdb_initial_token_123",
            sessionCookie: "session_cookie_abc",
            refreshHint: "hint_1",
            sessionID: "sess_001",
            tokenExpiresAt: "2026-12-31T00:00:00Z",
            spkiPins: ["sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="]
        )
        try await store.saveCredentials(initial, for: "prod")
        let loaded = try await store.readCredentials(for: "prod")
        #expect(loaded == initial)

        // Updating bearer token must preserve cookie, sessionID, and SPKI pins
        try await store.saveBearerToken("fdb_rotated_token_456", for: "prod")
        #expect(try await store.readBearerToken(for: "prod") == "fdb_rotated_token_456")
        #expect(try await store.readSessionCookie(for: "prod") == "session_cookie_abc")
        #expect(try await store.readSPKIPins(for: "prod") == initial.spkiPins)

        // Updating session cookie preserves bearer token and pins
        try await store.saveSessionCookie("session_cookie_xyz", for: "prod")
        #expect(try await store.readBearerToken(for: "prod") == "fdb_rotated_token_456")
        #expect(try await store.readSessionCookie(for: "prod") == "session_cookie_xyz")

        // Updating SPKI pins preserves auth secrets
        let newPins: Set<String> = ["sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="]
        try await store.saveSPKIPins(newPins, for: "prod")
        #expect(try await store.readSPKIPins(for: "prod") == newPins)
        #expect(try await store.readBearerToken(for: "prod") == "fdb_rotated_token_456")
    }

    @Test("Isolates credentials strictly per serverID under fdbase.server.<id>")
    func multiServerIsolation() async throws {
        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend)

        #expect(try KeychainStore.accountName(for: "prod") == "fdbase.server.prod")
        #expect(try KeychainStore.accountName(for: "staging") == "fdbase.server.staging")

        try await store.saveBearerToken("fdb_prod_secret", for: "prod")
        try await store.saveBearerToken("fdb_staging_secret", for: "staging")

        #expect(try await store.readBearerToken(for: "prod") == "fdb_prod_secret")
        #expect(try await store.readBearerToken(for: "staging") == "fdb_staging_secret")

        try await store.clearServer("prod")
        #expect(try await store.readCredentials(for: "prod") == nil)
        #expect(try await store.readBearerToken(for: "staging") == "fdb_staging_secret")
    }

    @Test("Wipes corrupted JSON payload safely and returns nil without crashing")
    func corruptedPayloadRecovery() async throws {
        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend)
        let account = try KeychainStore.accountName(for: "corrupt-srv")

        try backend.write(Data("{not valid json!!!".utf8), service: KeychainStore.defaultService, account: account)
        #expect(backend.rawCount() == 1)

        let result = try await store.readCredentials(for: "corrupt-srv")
        #expect(result == nil)
        #expect(backend.rawCount() == 0)
    }

    @Test("Rejects blank serverID")
    func rejectsBlankServerID() async {
        let store = KeychainStore(backend: InMemoryKeychainBackend())
        await #expect(throws: KeychainError.invalidServerID) {
            try await store.saveBearerToken("fdb_secret", for: "   ")
        }
    }
}
