import Foundation

/// Deterministic, idempotent SQLite schema migrator tracked via `PRAGMA user_version`.
public enum DatabaseMigrator: Sendable {
    public static let indexSchemaVersion: Int64 = 1
    public static let serverSchemaVersion: Int64 = 1

    static func migrateIndexDatabase(_ connection: SQLiteConnection) throws {
        let currentVersion = try connection.scalarInt64("PRAGMA user_version;") ?? 0
        if currentVersion >= indexSchemaVersion {
            return
        }

        try connection.inTransaction {
            if currentVersion < 1 {
                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS server_profiles (
                        id TEXT PRIMARY KEY NOT NULL,
                        name TEXT NOT NULL,
                        base_url TEXT NOT NULL,
                        spki_pin_sha256 TEXT,
                        added_at_epoch_ms INTEGER NOT NULL DEFAULT 0,
                        last_connected_at_epoch_ms INTEGER,
                        server_version TEXT,
                        is_active INTEGER NOT NULL DEFAULT 0
                    );
                    """)
                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS outbox_index (
                        idempotency_key TEXT PRIMARY KEY NOT NULL,
                        server_id TEXT NOT NULL
                    );
                    """)
                try connection.execute("""
                    CREATE INDEX IF NOT EXISTS idx_outbox_index_server
                    ON outbox_index (server_id);
                    """)
                try connection.execute("PRAGMA user_version = 1;")
            }
        }
    }

    static func migrateServerDatabase(_ connection: SQLiteConnection) throws {
        let currentVersion = try connection.scalarInt64("PRAGMA user_version;") ?? 0
        if currentVersion >= serverSchemaVersion {
            return
        }

        try connection.inTransaction {
            if currentVersion < 1 {
                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS brand_cache (
                        server_id TEXT PRIMARY KEY NOT NULL,
                        payload_json TEXT NOT NULL,
                        etag TEXT,
                        cached_at_epoch_ms INTEGER NOT NULL
                    );
                    """)

                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS spaces_cache (
                        id TEXT PRIMARY KEY NOT NULL,
                        slug TEXT NOT NULL,
                        name TEXT NOT NULL,
                        sort_order INTEGER NOT NULL,
                        payload_json TEXT NOT NULL,
                        cached_at_epoch_ms INTEGER NOT NULL
                    );
                    """)

                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS conversations_cache (
                        id TEXT PRIMARY KEY NOT NULL,
                        space_slug TEXT,
                        is_pinned INTEGER NOT NULL DEFAULT 0,
                        updated_at TEXT,
                        sort_order INTEGER NOT NULL,
                        payload_json TEXT NOT NULL,
                        cached_at_epoch_ms INTEGER NOT NULL
                    );
                    """)

                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS messages_cache (
                        id TEXT PRIMARY KEY NOT NULL,
                        conversation_id TEXT NOT NULL,
                        seq INTEGER,
                        sort_order INTEGER NOT NULL,
                        payload_json TEXT NOT NULL,
                        cached_at_epoch_ms INTEGER NOT NULL
                    );
                    """)
                try connection.execute("""
                    CREATE INDEX IF NOT EXISTS idx_messages_conversation
                    ON messages_cache (conversation_id, sort_order);
                    """)

                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS approvals_cache (
                        id TEXT PRIMARY KEY NOT NULL,
                        status TEXT NOT NULL,
                        sort_order INTEGER NOT NULL,
                        payload_json TEXT NOT NULL,
                        cached_at_epoch_ms INTEGER NOT NULL
                    );
                    """)

                try connection.execute("""
                    CREATE TABLE IF NOT EXISTS outbox_mutations (
                        idempotency_key TEXT PRIMARY KEY NOT NULL,
                        server_id TEXT NOT NULL,
                        mutation_type TEXT NOT NULL,
                        payload_json TEXT NOT NULL,
                        created_at_epoch_ms INTEGER NOT NULL,
                        attempt_count INTEGER NOT NULL DEFAULT 0,
                        last_error TEXT
                    );
                    """)
                try connection.execute("""
                    CREATE INDEX IF NOT EXISTS idx_outbox_created
                    ON outbox_mutations (created_at_epoch_ms);
                    """)

                try connection.execute("PRAGMA user_version = 1;")
            }
        }
    }
}
