import CryptoKit
import FDBCore
import Foundation

/// Native SQLite3 WAL offline cache store with strict physical file isolation per `serverID`,
/// atomic ``wipeServer(serverID:)`` deletion of `.sqlite` / `-wal` / `-shm` files on logout,
/// iOS `completeUntilFirstUserAuthentication` file protection, and fail-closed ``OutboxGuard``.
public actor SQLiteOfflineCacheStore: OfflineCacheStoreProtocol {
    public typealias ClockEpochMs = @Sendable () -> Int64

    private let baseDirectory: URL
    private let clockEpochMs: ClockEpochMs
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private var indexConnection: SQLiteConnection?
    private var serverConnections: [String: SQLiteConnection] = [:]

    public init(
        baseDirectory: URL,
        clockEpochMs: @escaping ClockEpochMs = { Int64(Date().timeIntervalSince1970 * 1000.0) }
    ) {
        self.baseDirectory = baseDirectory
        self.clockEpochMs = clockEpochMs
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys]
        self.encoder = jsonEncoder
        self.decoder = JSONDecoder()
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("FDBaseOfflineStore", isDirectory: true)
    }

    /// Returns the physical SQLite database URL for a given `serverID` (deterministic SHA-256
    /// filename preventing path traversal while strictly isolating each server on disk).
    public nonisolated func databaseFileURL(for serverID: String) throws -> URL {
        let clean = try Self.cleanServerID(serverID)
        let digest = SHA256.hash(data: Data(clean.utf8))
        let hexHash = digest.map { String(format: "%02x", $0) }.joined()
        return baseDirectory
            .appendingPathComponent("servers", isDirectory: true)
            .appendingPathComponent("server_\(hexHash).sqlite", isDirectory: false)
    }

    public nonisolated func indexDatabaseFileURL() -> URL {
        baseDirectory.appendingPathComponent("servers_index.sqlite", isDirectory: false)
    }

    /// Exposes current SQLite journal mode (e.g. `"wal"`) and `user_version` for a server DB.
    public func inspectServerDatabaseMeta(for serverID: String) throws -> (journalMode: String, userVersion: Int64) {
        let conn = try serverDatabase(for: serverID)
        let mode = (try conn.scalarString("PRAGMA journal_mode;") ?? "").lowercased()
        let version = try conn.scalarInt64("PRAGMA user_version;") ?? 0
        return (mode, version)
    }

    /// Explicitly re-runs deterministic migrations on both index & server DBs (idempotent).
    public func runMigrations(for serverID: String) throws {
        let idx = try indexDatabase()
        try DatabaseMigrator.migrateIndexDatabase(idx)
        let srv = try serverDatabase(for: serverID)
        try DatabaseMigrator.migrateServerDatabase(srv)
    }

    /// Closes all cached SQLite connections cleanly (useful before teardown/testing).
    public func closeAll() {
        for (_, conn) in serverConnections {
            conn.close()
        }
        serverConnections.removeAll()
        indexConnection?.close()
        indexConnection = nil
    }

    // MARK: - Wipe / Clear

    public func clearServerCache(serverID: String) async throws {
        try await wipeServer(serverID: serverID)
    }

    /// Atomically closes the per-server SQLite connection, removes its outbox index entries,
    /// and deletes its physical `.sqlite`, `.sqlite-wal`, and `.sqlite-shm` files from disk.
    public func wipeServer(serverID: String) async throws {
        let clean = try Self.cleanServerID(serverID)
        if let openConn = serverConnections.removeValue(forKey: clean) {
            openConn.close()
        }

        if let idx = try? indexDatabase() {
            try? idx.execute(
                "DELETE FROM outbox_index WHERE server_id = ?;",
                bindings: [.text(clean)]
            )
        }

        let dbURL = try databaseFileURL(for: clean)
        let pathsToRemove = [
            dbURL,
            URL(fileURLWithPath: dbURL.path + "-wal"),
            URL(fileURLWithPath: dbURL.path + "-shm"),
        ]
        for fileURL in pathsToRemove {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Server Profiles (Shared Index DB)

    public func upsertServerProfile(_ profile: ServerProfile) async throws {
        let cleanID = try Self.cleanServerID(profile.id)
        let conn = try indexDatabase()
        try conn.inTransaction {
            if profile.isActive {
                try conn.execute("UPDATE server_profiles SET is_active = 0;")
            }
            try conn.execute(
                """
                INSERT INTO server_profiles (
                    id, name, base_url, spki_pin_sha256,
                    added_at_epoch_ms, last_connected_at_epoch_ms, server_version, is_active
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    base_url = excluded.base_url,
                    spki_pin_sha256 = excluded.spki_pin_sha256,
                    added_at_epoch_ms = excluded.added_at_epoch_ms,
                    last_connected_at_epoch_ms = excluded.last_connected_at_epoch_ms,
                    server_version = excluded.server_version,
                    is_active = excluded.is_active;
                """,
                bindings: [
                    .text(cleanID),
                    .text(profile.name),
                    .text(profile.baseURL),
                    profile.spkiPinSHA256.map(SQLiteBindValue.text) ?? .null,
                    .int64(profile.addedAtEpochMs),
                    profile.lastConnectedAtEpochMs.map(SQLiteBindValue.int64) ?? .null,
                    profile.serverVersion.map(SQLiteBindValue.text) ?? .null,
                    .int64(profile.isActive ? 1 : 0),
                ]
            )
        }
    }

    public func listServerProfiles() async throws -> [ServerProfile] {
        let conn = try indexDatabase()
        return try conn.query(
            """
            SELECT id, name, base_url, spki_pin_sha256,
                   added_at_epoch_ms, last_connected_at_epoch_ms, server_version, is_active
            FROM server_profiles
            ORDER BY is_active DESC, added_at_epoch_ms ASC, id ASC;
            """
        ) { row in
            ServerProfile(
                id: row.text(at: 0),
                name: row.text(at: 1),
                baseURL: row.text(at: 2),
                spkiPinSHA256: row.optionalText(at: 3),
                addedAtEpochMs: row.int64(at: 4),
                lastConnectedAtEpochMs: row.optionalInt64(at: 5),
                serverVersion: row.optionalText(at: 6),
                isActive: row.int64(at: 7) != 0
            )
        }
    }

    public func getActiveServerProfile() async throws -> ServerProfile? {
        let conn = try indexDatabase()
        let rows = try conn.query(
            """
            SELECT id, name, base_url, spki_pin_sha256,
                   added_at_epoch_ms, last_connected_at_epoch_ms, server_version, is_active
            FROM server_profiles
            WHERE is_active = 1
            LIMIT 1;
            """
        ) { row in
            ServerProfile(
                id: row.text(at: 0),
                name: row.text(at: 1),
                baseURL: row.text(at: 2),
                spkiPinSHA256: row.optionalText(at: 3),
                addedAtEpochMs: row.int64(at: 4),
                lastConnectedAtEpochMs: row.optionalInt64(at: 5),
                serverVersion: row.optionalText(at: 6),
                isActive: row.int64(at: 7) != 0
            )
        }
        return rows.first
    }

    public func setActiveServer(serverID: String) async throws {
        let cleanID = try Self.cleanServerID(serverID)
        let conn = try indexDatabase()
        try conn.inTransaction {
            try conn.execute("UPDATE server_profiles SET is_active = 0;")
            try conn.execute(
                "UPDATE server_profiles SET is_active = 1 WHERE id = ?;",
                bindings: [.text(cleanID)]
            )
        }
    }

    public func removeServerProfile(serverID: String) async throws {
        let cleanID = try Self.cleanServerID(serverID)
        try await wipeServer(serverID: cleanID)
        let conn = try indexDatabase()
        try conn.execute(
            "DELETE FROM server_profiles WHERE id = ?;",
            bindings: [.text(cleanID)]
        )
    }

    // MARK: - Spaces

    public func cacheSpaces(_ spaces: [SpaceSummary], for serverID: String) async throws {
        let conn = try serverDatabase(for: serverID)
        let now = clockEpochMs()
        try conn.inTransaction {
            try conn.execute("DELETE FROM spaces_cache;")
            for (idx, space) in spaces.enumerated() {
                let json = try encodeJSON(space)
                try conn.execute(
                    """
                    INSERT OR REPLACE INTO spaces_cache (
                        id, slug, name, sort_order, payload_json, cached_at_epoch_ms
                    ) VALUES (?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(space.id),
                        .text(space.slug),
                        .text(space.name),
                        .int64(Int64(idx)),
                        .text(json),
                        .int64(now),
                    ]
                )
            }
        }
    }

    public func readSpaces(for serverID: String) async throws -> [SpaceSummary] {
        let conn = try serverDatabase(for: serverID)
        return try conn.query(
            "SELECT payload_json FROM spaces_cache ORDER BY sort_order ASC;"
        ) { row in
            try self.decodeJSON(SpaceSummary.self, from: row.text(at: 0))
        }
    }

    // MARK: - Conversations & Messages

    public func cacheConversations(_ conversations: [ConversationSummary], for serverID: String) async throws {
        let conn = try serverDatabase(for: serverID)
        let now = clockEpochMs()
        try conn.inTransaction {
            try conn.execute("DELETE FROM conversations_cache;")
            for (idx, conv) in conversations.enumerated() {
                let json = try encodeJSON(conv)
                try conn.execute(
                    """
                    INSERT OR REPLACE INTO conversations_cache (
                        id, space_slug, is_pinned, updated_at, sort_order, payload_json, cached_at_epoch_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(conv.id),
                        conv.spaceSlug.map(SQLiteBindValue.text) ?? .null,
                        .int64(conv.isPinned ? 1 : 0),
                        conv.updatedAt.map(SQLiteBindValue.text) ?? .null,
                        .int64(Int64(idx)),
                        .text(json),
                        .int64(now),
                    ]
                )
            }
        }
    }

    public func readConversations(for serverID: String) async throws -> [ConversationSummary] {
        let conn = try serverDatabase(for: serverID)
        return try conn.query(
            "SELECT payload_json FROM conversations_cache ORDER BY sort_order ASC;"
        ) { row in
            try self.decodeJSON(ConversationSummary.self, from: row.text(at: 0))
        }
    }

    public func cacheMessages(
        _ messages: [ChatMessage],
        conversationID: String,
        for serverID: String
    ) async throws {
        let conn = try serverDatabase(for: serverID)
        let now = clockEpochMs()
        try conn.inTransaction {
            try conn.execute(
                "DELETE FROM messages_cache WHERE conversation_id = ?;",
                bindings: [.text(conversationID)]
            )
            for (idx, msg) in messages.enumerated() {
                let json = try encodeJSON(msg)
                try conn.execute(
                    """
                    INSERT OR REPLACE INTO messages_cache (
                        id, conversation_id, seq, sort_order, payload_json, cached_at_epoch_ms
                    ) VALUES (?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(msg.id),
                        .text(conversationID),
                        msg.seq.map(SQLiteBindValue.int64) ?? .null,
                        .int64(Int64(idx)),
                        .text(json),
                        .int64(now),
                    ]
                )
            }
        }
    }

    public func readMessages(conversationID: String, for serverID: String) async throws -> [ChatMessage] {
        let conn = try serverDatabase(for: serverID)
        return try conn.query(
            """
            SELECT payload_json FROM messages_cache
            WHERE conversation_id = ?
            ORDER BY sort_order ASC;
            """,
            bindings: [.text(conversationID)]
        ) { row in
            try self.decodeJSON(ChatMessage.self, from: row.text(at: 0))
        }
    }

    // MARK: - Approvals

    public func cacheApprovals(_ approvals: [ApprovalItem], for serverID: String) async throws {
        let conn = try serverDatabase(for: serverID)
        let now = clockEpochMs()
        try conn.inTransaction {
            try conn.execute("DELETE FROM approvals_cache;")
            for (idx, item) in approvals.enumerated() {
                let json = try encodeJSON(item)
                try conn.execute(
                    """
                    INSERT OR REPLACE INTO approvals_cache (
                        id, status, sort_order, payload_json, cached_at_epoch_ms
                    ) VALUES (?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(item.id),
                        .text(item.status.rawValue),
                        .int64(Int64(idx)),
                        .text(json),
                        .int64(now),
                    ]
                )
            }
        }
    }

    public func readApprovals(for serverID: String) async throws -> [ApprovalItem] {
        let conn = try serverDatabase(for: serverID)
        return try conn.query(
            "SELECT payload_json FROM approvals_cache ORDER BY sort_order ASC;"
        ) { row in
            try self.decodeJSON(ApprovalItem.self, from: row.text(at: 0))
        }
    }

    // MARK: - Brand

    public func cacheBrand(_ brand: BrandConfig, etag: String?, for serverID: String) async throws {
        let cleanID = try Self.cleanServerID(serverID)
        let conn = try serverDatabase(for: cleanID)
        let json = try encodeJSON(brand)
        let now = clockEpochMs()
        try conn.execute(
            """
            INSERT OR REPLACE INTO brand_cache (
                server_id, payload_json, etag, cached_at_epoch_ms
            ) VALUES (?, ?, ?, ?);
            """,
            bindings: [
                .text(cleanID),
                .text(json),
                etag.map(SQLiteBindValue.text) ?? .null,
                .int64(now),
            ]
        )
    }

    public func readBrand(for serverID: String) async throws -> BrandConfig? {
        let cleanID = try Self.cleanServerID(serverID)
        let conn = try serverDatabase(for: cleanID)
        let rows = try conn.query(
            "SELECT payload_json FROM brand_cache WHERE server_id = ? LIMIT 1;",
            bindings: [.text(cleanID)]
        ) { row in
            try self.decodeJSON(BrandConfig.self, from: row.text(at: 0))
        }
        return rows.first
    }

    // MARK: - Guarded Draft Outbox

    /// Fail-closed entry point accepting a raw wire mutation type string; rejects forbidden
    /// high-risk intents (`approval_decide`, `delete_resource`, `permission_change`) and any
    /// unknown type before touching SQLite.
    public func enqueueRawOutboxMutation(
        idempotencyKey: String,
        serverID: String,
        rawMutationType: String,
        payloadJSON: String,
        createdAtEpochMs: Int64
    ) async throws {
        let intent = try OutboxGuard.requireAllowed(rawType: rawMutationType)
        _ = try OutboxGuard.requireValidUUIDKey(idempotencyKey)
        let mapped: OutboxMutationType
        switch intent {
        case .sendChatDraft:
            mapped = .chatMessageDraft
        case .draftNote:
            mapped = .noteDraft
        case .commentDraft:
            mapped = .commentDraft
        case .meetingAudioChunk:
            mapped = .meetingAudioChunk
        case .markRead, .approvalDecide, .deleteResource, .permissionChange:
            // Fail-closed: never silently coerce an unmapped intent into another OutboxMutationType
            throw OutboxGuardError.forbiddenMutationType(rawMutationType)
        }
        try await enqueueOutboxMutation(
            OutboxMutation(
                idempotencyKey: idempotencyKey,
                serverID: serverID,
                mutationType: mapped,
                payloadJSON: payloadJSON,
                createdAtEpochMs: createdAtEpochMs
            )
        )
    }

    public func enqueueOutboxMutation(_ mutation: OutboxMutation) async throws {
        try OutboxGuard.validate(mutation)
        let cleanServer = try Self.cleanServerID(mutation.serverID)
        let cleanKey = mutation.idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)

        let conn = try serverDatabase(for: cleanServer)
        try conn.execute(
            """
            INSERT INTO outbox_mutations (
                idempotency_key, server_id, mutation_type, payload_json,
                created_at_epoch_ms, attempt_count, last_error
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(idempotency_key) DO UPDATE SET
                mutation_type = excluded.mutation_type,
                payload_json = excluded.payload_json,
                created_at_epoch_ms = excluded.created_at_epoch_ms,
                attempt_count = excluded.attempt_count,
                last_error = excluded.last_error;
            """,
            bindings: [
                .text(cleanKey),
                .text(cleanServer),
                .text(mutation.mutationType.rawValue),
                .text(mutation.payloadJSON),
                .int64(mutation.createdAtEpochMs),
                .int64(Int64(mutation.attemptCount)),
                mutation.lastError.map(SQLiteBindValue.text) ?? .null,
            ]
        )

        let idx = try indexDatabase()
        try idx.execute(
            """
            INSERT OR REPLACE INTO outbox_index (idempotency_key, server_id)
            VALUES (?, ?);
            """,
            bindings: [.text(cleanKey), .text(cleanServer)]
        )
    }

    public func listPendingOutboxMutations(for serverID: String) async throws -> [OutboxMutation] {
        let cleanServer = try Self.cleanServerID(serverID)
        let conn = try serverDatabase(for: cleanServer)
        let rows = try conn.query(
            """
            SELECT idempotency_key, server_id, mutation_type, payload_json,
                   created_at_epoch_ms, attempt_count, last_error
            FROM outbox_mutations
            ORDER BY created_at_epoch_ms ASC;
            """
        ) { row -> OutboxMutation? in
            let rawType = row.text(at: 2)
            guard OutboxGuard.isAllowed(rawType: rawType),
                  let mutationType = OutboxMutationType(rawValue: rawType) else {
                return nil
            }
            return OutboxMutation(
                idempotencyKey: row.text(at: 0),
                serverID: row.text(at: 1),
                mutationType: mutationType,
                payloadJSON: row.text(at: 3),
                createdAtEpochMs: row.int64(at: 4),
                attemptCount: Int(row.int64(at: 5)),
                lastError: row.optionalText(at: 6)
            )
        }
        return rows.compactMap { $0 }
    }

    public func recordOutboxFailure(idempotencyKey: String, lastError: String?) async throws {
        let cleanKey = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { return }
        guard let serverID = try lookupServerID(forOutboxKey: cleanKey) else { return }
        let conn = try serverDatabase(for: serverID)
        try conn.execute(
            """
            UPDATE outbox_mutations
            SET attempt_count = attempt_count + 1,
                last_error = ?
            WHERE idempotency_key = ?;
            """,
            bindings: [
                lastError.map(SQLiteBindValue.text) ?? .null,
                .text(cleanKey),
            ]
        )
    }

    public func removeOutboxMutation(idempotencyKey: String) async throws {
        let cleanKey = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { return }
        if let serverID = try lookupServerID(forOutboxKey: cleanKey) {
            let conn = try serverDatabase(for: serverID)
            try conn.execute(
                "DELETE FROM outbox_mutations WHERE idempotency_key = ?;",
                bindings: [.text(cleanKey)]
            )
        }
        let idx = try indexDatabase()
        try idx.execute(
            "DELETE FROM outbox_index WHERE idempotency_key = ?;",
            bindings: [.text(cleanKey)]
        )
    }

    // MARK: - Private Connection Management

    private func indexDatabase() throws -> SQLiteConnection {
        if let existing = indexConnection {
            return existing
        }
        let conn = try SQLiteConnection(fileURL: indexDatabaseFileURL())
        try DatabaseMigrator.migrateIndexDatabase(conn)
        indexConnection = conn
        return conn
    }

    private func serverDatabase(for serverID: String) throws -> SQLiteConnection {
        let clean = try Self.cleanServerID(serverID)
        if let existing = serverConnections[clean] {
            return existing
        }
        let conn = try SQLiteConnection(fileURL: try databaseFileURL(for: clean))
        try DatabaseMigrator.migrateServerDatabase(conn)
        serverConnections[clean] = conn
        return conn
    }

    private func lookupServerID(forOutboxKey key: String) throws -> String? {
        let idx = try indexDatabase()
        let rows = try idx.query(
            "SELECT server_id FROM outbox_index WHERE idempotency_key = ? LIMIT 1;",
            bindings: [.text(key)]
        ) { row in
            row.text(at: 0)
        }
        return rows.first
    }

    private static func cleanServerID(_ serverID: String) throws -> String {
        let trimmed = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SQLiteStoreError.invalidServerID
        }
        return trimmed
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        try decoder.decode(type, from: Data(text.utf8))
    }
}
