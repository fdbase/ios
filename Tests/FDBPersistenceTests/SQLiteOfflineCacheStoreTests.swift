import FDBCore
import FDBPersistence
import Foundation
import Testing

@Suite("SQLiteOfflineCacheStore")
struct SQLiteOfflineCacheStoreTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fdb-sqlite-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Round-trips profiles, brand, spaces, conversations, messages, approvals, and outbox in WAL mode")
    func fullSchemaRoundTripAndWALMode() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SQLiteOfflineCacheStore(baseDirectory: dir, clockEpochMs: { 1_750_000_000_000 })

        // 1. Server Profiles
        let p1 = ServerProfile(id: "prod", name: "Production", baseURL: "https://prod.fdbase.io", addedAtEpochMs: 100, isActive: true)
        let p2 = ServerProfile(id: "staging", name: "Staging", baseURL: "https://stg.fdbase.io", addedAtEpochMs: 200, isActive: false)
        try await store.upsertServerProfile(p1)
        try await store.upsertServerProfile(p2)

        #expect(try await store.listServerProfiles().count == 2)
        #expect(try await store.getActiveServerProfile()?.id == "prod")

        try await store.setActiveServer(serverID: "staging")
        #expect(try await store.getActiveServerProfile()?.id == "staging")

        // 2. Brand
        let brand = BrandConfig(
            brandName: "FDBase Corp",
            brandNameZh: "星核企业版",
            palette: BrandPalette(accentColor: "#006FCA")
        )
        try await store.cacheBrand(brand, etag: "\"b1\"", for: "prod")
        #expect(try await store.readBrand(for: "prod") == brand)

        // Verify WAL mode & migration user_version
        let meta = try await store.inspectServerDatabaseMeta(for: "prod")
        #expect(meta.journalMode == "wal")
        #expect(meta.userVersion == DatabaseMigrator.serverSchemaVersion)

        // 3. Spaces
        let spaces = [
            SpaceSummary(id: "sp1", slug: "eng", name: "Engineering", fileCount: 12),
            SpaceSummary(id: "sp2", slug: "ops", name: "Operations", fileCount: 4),
        ]
        try await store.cacheSpaces(spaces, for: "prod")
        #expect(try await store.readSpaces(for: "prod") == spaces)

        // 4. Conversations & Messages
        let convs = [
            ConversationSummary(id: "c1", title: "Release Prep", spaceSlug: "eng", unreadCount: 3, isPinned: true, lastSeq: 12),
        ]
        try await store.cacheConversations(convs, for: "prod")
        #expect(try await store.readConversations(for: "prod") == convs)

        let msgs = [
            ChatMessage(id: "m1", conversationID: "c1", role: .user, content: "Status?", seq: 1),
            ChatMessage(id: "m2", conversationID: "c1", role: .assistant, content: "All green.", seq: 2),
        ]
        try await store.cacheMessages(msgs, conversationID: "c1", for: "prod")
        #expect(try await store.readMessages(conversationID: "c1", for: "prod") == msgs)
        #expect(try await store.readMessages(conversationID: "c2", for: "prod").isEmpty)

        // 5. Approvals
        let approvals = [
            ApprovalItem(id: "apr1", title: "Deploy v1.2", contextSummary: "Production rollout", riskLevel: .l3, status: .pending),
        ]
        try await store.cacheApprovals(approvals, for: "prod")
        #expect(try await store.readApprovals(for: "prod") == approvals)

        // 6. Guarded Outbox
        let key = UUID().uuidString
        let draft = OutboxMutation(
            idempotencyKey: key,
            serverID: "prod",
            mutationType: .chatMessageDraft,
            payloadJSON: #"{"conversation_id":"c1","content":"Offline draft"}"#,
            createdAtEpochMs: 1_750_000_000_123
        )
        try await store.enqueueOutboxMutation(draft)
        let pending = try await store.listPendingOutboxMutations(for: "prod")
        #expect(pending == [draft])

        try await store.recordOutboxFailure(idempotencyKey: key, lastError: "network_unavailable")
        let afterFail = try await store.listPendingOutboxMutations(for: "prod")
        #expect(afterFail.first?.attemptCount == 1)
        #expect(afterFail.first?.lastError == "network_unavailable")

        try await store.removeOutboxMutation(idempotencyKey: key)
        #expect(try await store.listPendingOutboxMutations(for: "prod").isEmpty)

        await store.closeAll()
    }

    @Test("Enforces strict physical per-server SQLite file isolation and atomic wipeServer deletion")
    func physicalPerServerIsolationAndAtomicWipe() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SQLiteOfflineCacheStore(baseDirectory: dir)
        let prodURL = try store.databaseFileURL(for: "prod")
        let stagingURL = try store.databaseFileURL(for: "staging")
        #expect(prodURL != stagingURL)

        // Path traversal serverID must stay safely inside baseDirectory/servers
        let traversalURL = try store.databaseFileURL(for: "../../etc/passwd")
        #expect(traversalURL.deletingLastPathComponent().lastPathComponent == "servers")

        try await store.cacheSpaces([SpaceSummary(id: "s1", slug: "prod-space", name: "Prod")], for: "prod")
        try await store.cacheSpaces([SpaceSummary(id: "s2", slug: "stg-space", name: "Staging")], for: "staging")

        #expect(FileManager.default.fileExists(atPath: prodURL.path))
        #expect(FileManager.default.fileExists(atPath: stagingURL.path))
        #expect(try await store.readSpaces(for: "prod").map(\.slug) == ["prod-space"])
        #expect(try await store.readSpaces(for: "staging").map(\.slug) == ["stg-space"])

        // Atomic wipeServer removes .sqlite, -wal, and -shm for prod ONLY
        try await store.wipeServer(serverID: "prod")
        #expect(!FileManager.default.fileExists(atPath: prodURL.path))
        #expect(!FileManager.default.fileExists(atPath: prodURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: prodURL.path + "-shm"))

        // Staging DB remains completely untouched
        #expect(FileManager.default.fileExists(atPath: stagingURL.path))
        #expect(try await store.readSpaces(for: "staging").map(\.slug) == ["stg-space"])

        await store.closeAll()
    }

    @Test("DatabaseMigrator is idempotent across repeated runs and store reopen")
    func migrationIdempotency() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store1 = SQLiteOfflineCacheStore(baseDirectory: dir)
        try await store1.cacheBrand(BrandConfig(brandName: "Persisted"), etag: "\"e1\"", for: "srv-1")
        try await store1.runMigrations(for: "srv-1")
        try await store1.runMigrations(for: "srv-1")
        await store1.closeAll()

        // Reopen fresh instance against same directory
        let store2 = SQLiteOfflineCacheStore(baseDirectory: dir)
        try await store2.runMigrations(for: "srv-1")
        #expect(try await store2.readBrand(for: "srv-1")?.brandName == "Persisted")
        let meta = try await store2.inspectServerDatabaseMeta(for: "srv-1")
        #expect(meta.userVersion == DatabaseMigrator.serverSchemaVersion)
        await store2.closeAll()
    }
}
