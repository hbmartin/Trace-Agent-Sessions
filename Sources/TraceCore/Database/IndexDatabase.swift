import Foundation
import GRDB
import os

/// Internal diagnostics never become presentation text or public Core API.
struct IndexFailureDiagnostic: Hashable, Sendable {
    let primary: Int32?
    let extended: Int32?
    let message: String

    init(_ error: Error) {
        let sqlite = error as? DatabaseError
        primary = sqlite?.resultCode.rawValue
        extended = sqlite?.extendedResultCode.rawValue
        message = sqlite.map { $0.message ?? "SQLite operation failed" } ?? error.localizedDescription
    }

    func log(operation: String, logger: Logger) {
        logger.error("\(operation, privacy: .public) failed; SQLite primary=\(primary.map(String.init) ?? "n/a", privacy: .public) extended=\(extended.map(String.init) ?? "n/a", privacy: .public); \(message, privacy: .private)")
    }

    static func safeDescription(_ error: Error, fallback: String) -> String {
        guard error is DatabaseError else { return error.localizedDescription }
        return fallback
    }
}

/// One owner retains episodes across passes; optional metadata reads share it
/// across their detached workers. Never hold the lock while logging.
final class IndexFailureEpisodes: Sendable {
    private struct Operation: Hashable { let name: String; let scope: String }
    private struct State {
        var failures: [Operation: Set<IndexFailureDiagnostic>] = [:]
        #if DEBUG
        var recorded: [(String, IndexFailureDiagnostic)] = []
        #endif
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let logger = Logger(subsystem: "me.haroldmartin.Trace", category: "Index database")

    func record(_ error: Error, operation: String, scope: String = "") {
        guard error is DatabaseError else { return }
        let diagnostic = IndexFailureDiagnostic(error)
        let inserted = state.withLock { state in
            let inserted = state.failures[.init(name: operation, scope: scope), default: []].insert(diagnostic).inserted
            #if DEBUG
            if inserted { state.recorded.append((operation, diagnostic)) }
            #endif
            return inserted
        }
        if inserted { diagnostic.log(operation: operation, logger: logger) }
    }

    func succeeded(_ operation: String, scope: String = "") {
        state.withLock { $0.failures[.init(name: operation, scope: scope)] = nil }
    }

    #if DEBUG
    var recordedForTesting: [(String, IndexFailureDiagnostic)] { state.withLock { $0.recorded } }
    #endif
}

public enum IndexDatabaseError: LocalizedError {
    case timestampCollisionLimit
    case invalidSessionCursor

    public var errorDescription: String? {
        switch self {
        case .timestampCollisionLimit:
            "No message identifiers remain available."
        case .invalidSessionCursor:
            "The session page belongs to a different project."
        }
    }
}

struct IndexedSourceState: Sendable {
    let id: Int64
    let rootID: Int64
    let agent: AgentKind
    let format: SourceFormat
    let path: String
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modificationNanoseconds: Int64
    let scannedBytes: Int64
    let headHash: Data
    let headLength: Int
    let contentGeneration: Int64
    let contentSessionID: String?
    let metadataSessionID: String?
    let fallbackTimestampMilliseconds: Int64?
    let lastValidTimestampMilliseconds: Int64?
    let isPlaceholder: Bool
    let lastError: String?
    let hadRecordedError: Bool
}

struct DiscoveryErrorReplacement: Sendable {
    let rootID: Int64
    let scannedScopes: Set<RootRelativeScope>
    let failures: [NormalizedDiscoveryFailure]
}

struct IndexedSourcePath: Sendable {
    struct Revision: Sendable {
        let device, inode, contentGeneration, scannedBytes: Int64
    }
    let id: Int64
    let rootID: Int64
    let path: String
    var revision: Revision?
}

enum CodexNameUpdatePolicy: Equatable, Sendable {
    case fillMissing
    case partial
    case complete
}

private struct StoredRootIdentity: Hashable {
    let agent: String
    let path: String
}

private struct StoredRecoveryRow: Sendable {
    let rootID: Int64
    let relativeScope: String
    let agent: String
    let rootPath: String
    let isDefault: Bool
}

/// Immutable query inputs. Each row is normalized once for each needed policy;
/// walking its ancestors is independent of the number of requested scopes.
private struct ReconciliationScopeMatcher: Sendable {
    let sensitive: Set<String>, insensitive: Set<String>
    let minimumSensitiveLength: Int, minimumInsensitiveLength: Int
    init(_ scopes: [TraceFileIO.CanonicalPath]) {
        sensitive = Set(scopes.filter(\.isCaseSensitive).map { $0.path.precomposedStringWithCanonicalMapping })
        insensitive = Set(scopes.filter { !$0.isCaseSensitive }.map {
            TraceFileIO.comparisonKey($0.path, caseSensitive: false).precomposedStringWithCanonicalMapping
        })
        minimumSensitiveLength = sensitive.map { $0.utf8.count }.min() ?? Int.max
        minimumInsensitiveLength = insensitive.map { $0.utf8.count }.min() ?? Int.max
    }
    private func contains(_ key: String, in scopes: Set<String>, minimumLength: Int) -> Bool {
        var candidate = key
        while true {
            if scopes.contains(candidate) { return true }
            guard candidate != "/", let slash = candidate.lastIndex(of: "/") else { return false }
            if slash == candidate.startIndex { return scopes.contains("/") }
            let parent = candidate[..<slash]
            guard parent.utf8.count >= minimumLength else { return false }
            candidate = String(parent)
        }
    }
    func contains(_ path: String) -> Bool {
        if !sensitive.isEmpty, contains(path.precomposedStringWithCanonicalMapping, in: sensitive, minimumLength: minimumSensitiveLength) { return true }
        return !insensitive.isEmpty && contains(TraceFileIO.comparisonKey(path, caseSensitive: false).precomposedStringWithCanonicalMapping, in: insensitive, minimumLength: minimumInsensitiveLength)
    }
}

// A slot is owned by exactly one GRDB connection. Both setting the matcher and
// invoking its SQL function occur synchronously on that connection's queue.
// Neither the function nor the weak lookup table retains the database/actor.
private final class ReconciliationMatcherSlot: @unchecked Sendable {
    var matcher: ReconciliationScopeMatcher?
}
private final class ReconciliationFunctions: Sendable {
    private final class WeakSlot: @unchecked Sendable {
        weak var value: ReconciliationMatcherSlot?
        init(_ value: ReconciliationMatcherSlot) { self.value = value }
    }
    private let slots = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: WeakSlot]())
    #if DEBUG
    let predicates = OSAllocatedUnfairLock(initialState: 0)
    #endif
    #if DEBUG || TRACE_CHECKPOINT_BENCHMARK
    let registrations = OSAllocatedUnfairLock(initialState: 0)
    #endif
    func install(in db: Database) {
        let slot = ReconciliationMatcherSlot()
        let identity = ObjectIdentifier(db)
        slots.withLock { values in
            values = values.filter { $0.value.value != nil }
            values[identity] = WeakSlot(slot)
        }
        #if DEBUG || TRACE_CHECKPOINT_BENCHMARK
        registrations.withLock { $0 += 1 }
        #endif
        // The query-local context changes between executions: do not declare
        // this context-dependent function pure or permit constant folding.
        db.add(function: DatabaseFunction("trace_reconciliation_matches", argumentCount: 1, pure: false) { [slot, self] values in
            guard let matcher = slot.matcher, let path = String.fromDatabaseValue(values[0]) else {
                throw SessionSourceError.malformedRecord("reconciliation matcher context unavailable")
            }
            #if DEBUG
            predicates.withLock { $0 += 1 }
            #endif
            return matcher.contains(path)
        })
    }
    func withMatcher<T>(_ matcher: ReconciliationScopeMatcher, in db: Database, _ body: () throws -> T) throws -> T {
        let identity = ObjectIdentifier(db)
        guard let slot = slots.withLock({ $0[identity]?.value }) else {
            throw SessionSourceError.malformedRecord("reconciliation connection unavailable")
        }
        let previous = slot.matcher
        slot.matcher = matcher
        defer { slot.matcher = previous }
        return try body()
    }
}

public actor IndexDatabase {
    private struct SourcePathKey: Hashable, Sendable { let agent: String; let rootID: Int64 }
    private struct WriterVersion: Equatable, Sendable {
        let connection: ObjectIdentifier
        let dataVersion: Int

        init(_ db: Database) throws {
            connection = ObjectIdentifier(db)
            guard let version = try Int.fetchOne(db, sql: "PRAGMA data_version") else {
                throw DatabaseError(resultCode: .SQLITE_ERROR, message: "Missing writer data version")
            }
            dataVersion = version
        }
    }
    private struct SourcePathMembership: Sendable {
        let key: SourcePathKey
        let nonASCII: Bool
    }
    // Counts, not path copies: retained state is bounded by configured roots.
    private var nonASCIIPathCounts: [SourcePathKey: Int] = [:]
    private var sourcePathCacheContext: WriterVersion?
    private nonisolated let reconciliationFunctions: ReconciliationFunctions

    private nonisolated static func sourcePathMembership(id: Int64, in db: Database) throws -> SourcePathMembership? {
        guard let row = try Row.fetchOne(db, sql: "SELECT agent, root_id, path FROM source_file WHERE id=?", arguments: [id]) else { return nil }
        let path: String = row["path"]
        return .init(key: .init(agent: row["agent"], rootID: row["root_id"]), nonASCII: !path.utf8.allSatisfy { $0 < 128 })
    }

    /// All membership mutations are synchronous actor operations. Publish deltas
    /// only after commit, retaining the old external-writer qualification until
    /// the next read snapshot validates it again.
    private func changingSourcePaths<T>(ids: [Int64] = [],
        matching: ((Database) throws -> [Int64])? = nil,
        _ body: (Database) throws -> (T, [Int64])) throws -> T {
        let tracking = !nonASCIIPathCounts.isEmpty
        let (result, before, after) = try pool.write { db in
            let observedIDs = tracking ? ids + (try matching?(db) ?? []) : []
            let before = try Set(observedIDs).compactMap { try Self.sourcePathMembership(id: $0, in: db) }
            let (result, inserted) = try body(db)
            let after = tracking ? try Set(observedIDs + inserted).compactMap { try Self.sourcePathMembership(id: $0, in: db) } : []
            return (result, before, after)
        }
        var deltas: [SourcePathKey: Int] = [:]
        for item in before where item.nonASCII { deltas[item.key, default: 0] -= 1 }
        for item in after where item.nonASCII { deltas[item.key, default: 0] += 1 }
        for (key, delta) in deltas {
            guard let count = nonASCIIPathCounts[key] else { continue }
            // An external writer may have changed membership. Never turn an
            // inconsistent count into permission to skip a fallback.
            if count + delta < 0 { nonASCIIPathCounts.removeValue(forKey: key) }
            else { nonASCIIPathCounts[key] = count + delta }
        }
        return result
    }

    private var transcriptReadRevision: UInt64 = 0
    private var codexNameWriteTransactionCount = 0
    private var failNextCodexTitleLookupForTesting = false

    func failCodexTitleLookupOnceForTesting() {
        failNextCodexTitleLookupForTesting = true
    }

    func codexNameWriteTransactionCountForTesting() -> Int {
        codexNameWriteTransactionCount
    }
    public static let schemaVersion = 20
    public static let indexFormatVersion = 7
    private static let sourceStateSelection = """
        sf.*,
        (sf.last_error IS NOT NULL OR EXISTS (
            SELECT 1 FROM adapter_health ah
            WHERE ah.source_file_id=sf.id AND ah.last_error IS NOT NULL
        )) AS had_recorded_error
        """
    public nonisolated let contentWasResetOnOpen: Bool
    private struct CheckpointContext: Sendable { var generation: IndexContentGeneration; var scope: IndexScope }
    private nonisolated let generationState: OSAllocatedUnfairLock<CheckpointContext>
    public nonisolated var contentGeneration: IndexContentGeneration { generationState.withLock { $0.generation } }
    /// Scope published only after its database transaction commits. This read
    /// remains available during same-database monitoring replacement.
    public nonisolated var committedIndexScope: IndexScope { generationState.withLock { $0.scope } }
    nonisolated var checkpointScope: IndexScope { committedIndexScope }
    nonisolated var checkpointContext: (generation: IndexContentGeneration, scope: IndexScope) {
        generationState.withLock { ($0.generation, $0.scope) }
    }
    private let pool: DatabasePool
    private let url: URL

    public static func defaultURL() throws -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("me.haroldmartin.Trace", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("index.sqlite")
    }

    public init(url: URL) throws {
        try self.init(url: url, configuration: Configuration())
    }

    init(url: URL, configuration: Configuration) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var configuration = configuration
        configuration.busyMode = .timeout(5)
        let functions = ReconciliationFunctions()
        reconciliationFunctions = functions
        let supportedAgents = AgentKind.allCases.map {
            "SELECT '\($0.rawValue.replacingOccurrences(of: "'", with: "''"))' AS agent"
        }.joined(separator: " UNION ALL ")
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
            try db.execute(sql: "PRAGMA mmap_size = 268435456")
            try db.execute(sql: "CREATE TEMP VIEW supported_agent(agent) AS \(supportedAgents)")
            functions.install(in: db)

        }
        pool = try DatabasePool(path: url.path, configuration: configuration)
        try Self.migrate(pool)
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO trace_meta(key, value) VALUES ('usage_rollups_dirty', '1')")
            try db.execute(sql: "DELETE FROM trace_meta WHERE key='message_id_overflow'")
        }
        contentWasResetOnOpen = try Self.rebuildContentIfNeeded(pool)
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO trace_meta(key,value) VALUES ('content_generation', ?)",
                arguments: [UUID().uuidString + ":" + UUID().uuidString])
        }
        generationState = OSAllocatedUnfairLock(initialState: try pool.read { db in
            CheckpointContext(generation: try Self.readContentGeneration(db), scope: try Self.readIndexScope(db))
        })
    }

    private static func markRollupsDirty(_ db: Database) throws {
        try db.execute(sql: "UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty'")
    }

    private static func migrate(_ pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("trace-v1") { db in
            try db.execute(sql: """
                CREATE TABLE trace_meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );

                CREATE TABLE source_root (
                    id INTEGER PRIMARY KEY,
                    agent TEXT NOT NULL,
                    path TEXT NOT NULL UNIQUE,
                    is_default INTEGER NOT NULL,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    last_scan_ms INTEGER,
                    last_error TEXT
                );

                CREATE TABLE source_file (
                    id INTEGER PRIMARY KEY,
                    root_id INTEGER NOT NULL REFERENCES source_root(id) ON DELETE CASCADE,
                    agent TEXT NOT NULL,
                    format TEXT NOT NULL,
                    path TEXT NOT NULL UNIQUE,
                    dev INTEGER NOT NULL,
                    inode INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    mtime_ns INTEGER NOT NULL,
                    scanned_bytes INTEGER NOT NULL DEFAULT 0,
                    head_hash BLOB NOT NULL,
                    head_length INTEGER NOT NULL,
                    adapter_version INTEGER NOT NULL DEFAULT 1,
                    last_error TEXT
                );

                CREATE TABLE adapter_health (
                    source_file_id INTEGER PRIMARY KEY REFERENCES source_file(id) ON DELETE CASCADE,
                    last_success_ms INTEGER,
                    last_error TEXT,
                    error_count INTEGER NOT NULL DEFAULT 0
                );

                CREATE TABLE project (
                    id INTEGER PRIMARY KEY,
                    canonical_key TEXT NOT NULL UNIQUE,
                    root_path TEXT NOT NULL,
                    display_name TEXT NOT NULL
                );

                CREATE TABLE session (
                    id INTEGER PRIMARY KEY,
                    project_id INTEGER NOT NULL REFERENCES project(id),
                    source_file_id INTEGER NOT NULL REFERENCES source_file(id) ON DELETE CASCADE,
                    agent TEXT NOT NULL,
                    external_id TEXT NOT NULL,
                    started_at INTEGER NOT NULL,
                    last_activity_at INTEGER NOT NULL,
                    message_count INTEGER NOT NULL DEFAULT 0,
                    title TEXT,
                    had_error INTEGER NOT NULL DEFAULT 0,
                    UNIQUE(source_file_id, external_id)
                );

                CREATE TABLE message (
                    id INTEGER PRIMARY KEY,
                    source_file_id INTEGER NOT NULL REFERENCES source_file(id) ON DELETE CASCADE,
                    session_id INTEGER NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                    source_key TEXT NOT NULL,
                    seq INTEGER NOT NULL,
                    external_uuid TEXT,
                    role TEXT NOT NULL,
                    ts INTEGER NOT NULL,
                    loc_kind TEXT NOT NULL,
                    loc_offset INTEGER,
                    loc_length INTEGER,
                    loc_key TEXT,
                    char_count INTEGER NOT NULL,
                    prefix TEXT NOT NULL,
                    tool_summary TEXT,
                    tool_name TEXT,
                    is_sidechain INTEGER NOT NULL DEFAULT 0,
                    has_error INTEGER NOT NULL DEFAULT 0,
                    UNIQUE(source_file_id, source_key)
                );

                CREATE VIRTUAL TABLE message_fts USING fts5(
                    body,
                    content='',
                    contentless_delete=1,
                    tokenize='unicode61 remove_diacritics 2'
                );

                CREATE TABLE usage_observation (
                    id INTEGER PRIMARY KEY,
                    source_file_id INTEGER NOT NULL REFERENCES source_file(id) ON DELETE CASCADE,
                    session_id INTEGER NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                    source_key TEXT NOT NULL,
                    agent TEXT NOT NULL,
                    dedupe_key TEXT NOT NULL,
                    ts INTEGER NOT NULL,
                    model TEXT NOT NULL,
                    input_tokens INTEGER,
                    output_tokens INTEGER,
                    cache_write_tokens INTEGER,
                    cache_read_tokens INTEGER,
                    reasoning_tokens INTEGER,
                    is_sidechain INTEGER NOT NULL DEFAULT 0,
                    UNIQUE(source_file_id, source_key)
                );

                CREATE TABLE usage_daily (
                    day TEXT NOT NULL,
                    project_id INTEGER NOT NULL REFERENCES project(id),
                    model TEXT NOT NULL,
                    is_sidechain INTEGER NOT NULL,
                    input_tokens INTEGER NOT NULL,
                    output_tokens INTEGER NOT NULL,
                    cache_write_tokens INTEGER NOT NULL,
                    cache_read_tokens INTEGER NOT NULL,
                    reasoning_tokens INTEGER NOT NULL,
                    PRIMARY KEY(day, project_id, model, is_sidechain)
                );

                CREATE INDEX idx_source_inode ON source_file(dev, inode);
                CREATE INDEX idx_session_recent ON session(last_activity_at DESC);
                CREATE INDEX idx_session_project ON session(project_id, last_activity_at DESC);
                CREATE INDEX idx_message_session ON message(session_id, seq);
                CREATE INDEX idx_message_ts ON message(ts DESC);
                CREATE INDEX idx_usage_dedupe ON usage_observation(agent, dedupe_key);
                """)
            try db.execute(
                sql: "INSERT INTO trace_meta(key, value) VALUES ('schema_version', ?), ('index_format_version', ?), ('index_scope', ?)",
                arguments: ["1", String(indexFormatVersion), String(IndexScope.proseOnly.rawValue)]
            )
        }
        migrator.registerMigration("trace-v2-details") { db in
            try db.execute(sql: "ALTER TABLE message ADD COLUMN section_flags INTEGER")
            try db.execute(sql: "UPDATE trace_meta SET value='2' WHERE key='schema_version'")
            try db.execute(sql: """
                CREATE TABLE session_failure (
                    session_id INTEGER NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                    source_key TEXT NOT NULL,
                    ts INTEGER NOT NULL,
                    kind TEXT NOT NULL,
                    tool_name TEXT,
                    detail TEXT NOT NULL,
                    locator BLOB,
                    PRIMARY KEY(session_id, source_key)
                );
                """)
        }
        migrator.registerMigration("trace-v3-session-metadata") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN first_user_message TEXT")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN generated_title TEXT")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN has_plan INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE source_file ADD COLUMN metadata_revision TEXT")
            try db.execute(sql: "UPDATE session SET first_user_message=title")
            try db.execute(sql: "UPDATE trace_meta SET value='3' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v4-source-generation") { db in
            try db.execute(sql: "ALTER TABLE source_file ADD COLUMN content_generation INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "UPDATE trace_meta SET value='4' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v5-usage-project") { db in
            try db.execute(sql: "ALTER TABLE usage_observation ADD COLUMN project_id INTEGER REFERENCES project(id)")
            try db.execute(sql: "UPDATE usage_observation SET project_id=(SELECT project_id FROM session WHERE session.id=usage_observation.session_id)")
            try db.execute(sql: "UPDATE trace_meta SET value='5' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v6-checkpoint-context") { db in
            try db.execute(sql: "ALTER TABLE source_file ADD COLUMN content_session_id TEXT")
            try db.execute(sql: "ALTER TABLE source_file ADD COLUMN metadata_session_id TEXT")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN error_revision INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "UPDATE session SET error_revision=(SELECT count(*) FROM session_failure WHERE session_id=session.id)")
            try db.execute(sql: "CREATE INDEX idx_usage_project ON usage_observation(project_id)")
            try db.execute(sql: "CREATE INDEX idx_source_error ON source_file(id) WHERE last_error IS NOT NULL")
            try db.execute(sql: "UPDATE trace_meta SET value='6' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v7-source-placeholders") { db in
            try db.execute(sql: "ALTER TABLE source_file ADD COLUMN is_placeholder INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: """
                UPDATE source_file SET is_placeholder=1
                WHERE dev=0 AND inode=0 AND size=0 AND mtime_ns=0
                    AND scanned_bytes=0 AND head_length=0 AND length(head_hash)=0
                """)
            try db.execute(sql: "UPDATE trace_meta SET value='7' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v8-fsevents-checkpoints") { db in
            try db.execute(sql: """
                CREATE TABLE fsevents_checkpoint (
                    volume_id TEXT PRIMARY KEY,
                    event_id TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL
                )
                """)
            try db.execute(sql: "UPDATE trace_meta SET value='8' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v9-reset-fsevents-checkpoints") { db in
            // v8 could retain a watermark after the indexed content was reset. Force one
            // reconciliation on upgrade so no installation can preserve that stale state.
            try db.execute(sql: "DELETE FROM fsevents_checkpoint")
            try db.execute(sql: "UPDATE trace_meta SET value='9' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v10-scoped-discovery-errors") { db in
            try db.execute(sql: """
                CREATE TABLE source_scan_error (
                    id INTEGER PRIMARY KEY,
                    root_id INTEGER NOT NULL REFERENCES source_root(id) ON DELETE CASCADE,
                    scope_path TEXT NOT NULL,
                    error TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    UNIQUE(root_id, scope_path)
                );
                INSERT INTO source_scan_error(root_id, scope_path, error, updated_at_ms)
                SELECT id, path, last_error, coalesce(last_scan_ms, 0)
                FROM source_root WHERE last_error IS NOT NULL;
                UPDATE source_root SET last_error=NULL;
                UPDATE trace_meta SET value='10' WHERE key='schema_version';
                """)
        }
        migrator.registerMigration("trace-v11-remove-redundant-scan-error-index") { db in
            try db.execute(sql: "DROP INDEX IF EXISTS idx_source_scan_error_root")
            try db.execute(sql: "UPDATE trace_meta SET value='11' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v12-relative-discovery-scopes") { db in
            try db.execute(sql: """
                DROP TABLE source_scan_error;

                CREATE TABLE source_root_v12 (
                    id INTEGER PRIMARY KEY,
                    agent TEXT NOT NULL,
                    path TEXT NOT NULL,
                    is_default INTEGER NOT NULL,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    last_scan_ms INTEGER,
                    last_error TEXT,
                    UNIQUE(agent, path)
                );
                INSERT INTO source_root_v12(
                    id, agent, path, is_default, enabled, last_scan_ms, last_error
                )
                SELECT id, agent, path, is_default, enabled, last_scan_ms, last_error
                FROM source_root;
                DROP TABLE source_root;
                ALTER TABLE source_root_v12 RENAME TO source_root;

                CREATE TABLE source_scan_error (
                    id INTEGER PRIMARY KEY,
                    root_id INTEGER NOT NULL REFERENCES source_root(id) ON DELETE CASCADE,
                    relative_scope TEXT NOT NULL,
                    error TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL,
                    UNIQUE(root_id, relative_scope)
                );
                UPDATE trace_meta SET value='12' WHERE key='schema_version';
                """)
        }
        migrator.registerMigration("trace-v13-agent-source-identity") { db in
            try advanceContentGeneration(in: db)
            // source_file is derived cache data. Empty it before replacing the
            // shipped UNIQUE(path) table so foreign-key cascades are deliberate.
            try db.execute(sql: """
                DELETE FROM message_fts;
                DELETE FROM session_failure;
                DELETE FROM message;
                DELETE FROM usage_observation;
                DELETE FROM session;
                DELETE FROM adapter_health;
                DELETE FROM usage_daily;
                DELETE FROM source_file;
                DELETE FROM project;
                DELETE FROM fsevents_checkpoint;
                UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty';

                CREATE TABLE source_file_v13 (
                    id INTEGER PRIMARY KEY,
                    root_id INTEGER NOT NULL REFERENCES source_root(id) ON DELETE CASCADE,
                    agent TEXT NOT NULL,
                    format TEXT NOT NULL,
                    path TEXT NOT NULL,
                    dev INTEGER NOT NULL,
                    inode INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    mtime_ns INTEGER NOT NULL,
                    scanned_bytes INTEGER NOT NULL DEFAULT 0,
                    head_hash BLOB NOT NULL,
                    head_length INTEGER NOT NULL,
                    adapter_version INTEGER NOT NULL DEFAULT 1,
                    last_error TEXT,
                    metadata_revision TEXT,
                    content_generation INTEGER NOT NULL DEFAULT 0,
                    content_session_id TEXT,
                    metadata_session_id TEXT,
                    is_placeholder INTEGER NOT NULL DEFAULT 0,
                    UNIQUE(agent, path)
                );
                DROP TABLE source_file;
                ALTER TABLE source_file_v13 RENAME TO source_file;
                CREATE INDEX idx_source_inode ON source_file(dev, inode);
                CREATE INDEX idx_source_error ON source_file(id) WHERE last_error IS NOT NULL;
                UPDATE trace_meta SET value='13' WHERE key='schema_version';
                """)
        }
        migrator.registerMigration("trace-v14-supported-agent-rollups", foreignKeyChecks: .immediate) { db in
            try db.execute(sql: """
                DELETE FROM usage_daily;
                UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty';
                UPDATE trace_meta SET value='14' WHERE key='schema_version';
                """)
        }
        migrator.registerMigration("trace-v15-supported-agent-view", foreignKeyChecks: .immediate) { db in
            let rows = AgentKind.allCases.map {
                "SELECT '\($0.rawValue.replacingOccurrences(of: "'", with: "''"))' AS agent"
            }.joined(separator: " UNION ALL ")
            try db.execute(sql: "CREATE VIEW supported_agent(agent) AS \(rows)")
            try db.execute(sql: "UPDATE trace_meta SET value='15' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v16-temporary-supported-agent-view", foreignKeyChecks: .immediate) { db in
            try db.execute(sql: "UPDATE trace_meta SET value='16' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v17-codex-name-provenance", foreignKeyChecks: .immediate) { db in
            // A locally applied early v16 may have removed the stored view.
            let rows = AgentKind.allCases.map {
                "SELECT '\($0.rawValue.replacingOccurrences(of: "'", with: "''"))' AS agent"
            }.joined(separator: " UNION ALL ")
            try db.execute(sql: "CREATE VIEW IF NOT EXISTS main.supported_agent(agent) AS \(rows)")
            let columns = try Set(db.columns(in: "session").map(\.name))
            if !columns.contains("codex_name_origin") {
                try db.execute(sql: "ALTER TABLE session ADD COLUMN codex_name_origin TEXT")
            }
            if !columns.contains("codex_applied_name") {
                try db.execute(sql: "ALTER TABLE session ADD COLUMN codex_applied_name TEXT")
            }
            try db.execute(sql: "UPDATE trace_meta SET value='17' WHERE key='schema_version'")
        }
        migrator.registerMigration("trace-v18-timestamps-and-usage-session-index", foreignKeyChecks: .immediate) { db in
            let columns = try Set(db.columns(in: "source_file").map(\.name))
            if !columns.contains("fallback_ts") {
                try db.execute(sql: "ALTER TABLE source_file ADD COLUMN fallback_ts INTEGER")
            }
            if !columns.contains("last_valid_ts") {
                try db.execute(sql: "ALTER TABLE source_file ADD COLUMN last_valid_ts INTEGER")
            }
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_usage_session ON usage_observation(session_id);
                UPDATE trace_meta SET value='18' WHERE key='schema_version';
                """)
        }
        migrator.registerMigration("trace-v19-navigation-moves-and-checkpoint-epochs", foreignKeyChecks: .immediate) { db in
            try db.execute(sql: """
                CREATE TABLE source_move_alias (
                    generation TEXT NOT NULL,
                    agent TEXT NOT NULL,
                    prior_root TEXT NOT NULL,
                    prior_path TEXT NOT NULL,
                    external_id TEXT NOT NULL,
                    source_file_id INTEGER NOT NULL REFERENCES source_file(id) ON DELETE CASCADE,
                    source_generation INTEGER NOT NULL,
                    PRIMARY KEY(generation, agent, prior_root, prior_path, external_id)
                );
                CREATE INDEX idx_source_move_alias_source ON source_move_alias(source_file_id);
                ALTER TABLE fsevents_checkpoint ADD COLUMN epoch TEXT NOT NULL DEFAULT 'legacy';
                UPDATE trace_meta SET value='19' WHERE key='schema_version';
                """)
        }
        migrator.registerMigration("trace-v20-nested-root-reconciliation", foreignKeyChecks: .immediate) { db in
            try db.execute(sql: "ALTER TABLE source_root ADD COLUMN full_reconciliation_token TEXT")
            // Older discovery errors have no kind. Conservatively recover strict
            // ancestors of root-level errors once when opening an existing index.
            let rows = try Row.fetchAll(db, sql: """
                SELECT r.id, r.agent, r.path, r.is_default, EXISTS(
                    SELECT 1 FROM source_scan_error e WHERE e.root_id=r.id AND e.relative_scope=''
                ) AS has_root_error
                FROM source_root r WHERE r.enabled=1
                """)
            let roots = rows.compactMap { row -> (Int64, SourceRoot, Bool)? in
                guard let agent = AgentKind(rawValue: row["agent"]) else { return nil }
                let root = SourceRoot(agent: agent, url: URL(fileURLWithPath: row["path"]),
                    isDefault: row["is_default"])
                return (row["id"], root, row["has_root_error"])
            }
            var failedPaths: [AgentKind: [TraceFileIO.CanonicalPath]] = [:]
            for (_, root, hasRootError) in roots where hasRootError {
                failedPaths[root.agent, default: []].append(root.mappingContext.scanPath)
            }
            for (id, root, _) in roots {
                guard let paths = failedPaths[root.agent] else { continue }
                let context = root.mappingContext
                if paths.contains(where: { root.scope(forScanPath: $0, in: context)?.relativeScope.isRoot == false }) {
                    try db.execute(sql: "UPDATE source_root SET full_reconciliation_token=? WHERE id=?",
                        arguments: [UUID().uuidString, id])
                }
            }
            try db.execute(sql: "UPDATE trace_meta SET value='20' WHERE key='schema_version'")
        }
        try migrator.migrate(pool)
    }

    private static func rebuildContentIfNeeded(_ pool: DatabasePool) throws -> Bool {
        try pool.writeWithoutTransaction { db -> Bool in
            let stored = try String.fetchOne(
                db,
                sql: "SELECT value FROM trace_meta WHERE key='index_format_version'"
            )
            guard stored != String(indexFormatVersion) else { return false }
            try db.inTransaction {
                try Self.advanceContentGeneration(in: db)
                try db.execute(sql: "DELETE FROM message_fts")
                try db.execute(sql: "DELETE FROM usage_daily")
                try db.execute(sql: "DELETE FROM source_file")
                try db.execute(sql: "DELETE FROM source_root")
                try db.execute(sql: "DELETE FROM project")
                try db.execute(sql: "DELETE FROM fsevents_checkpoint")
                try markRollupsDirty(db)
                try db.execute(
                    sql: "INSERT INTO trace_meta(key, value) VALUES ('index_format_version', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                    arguments: [String(indexFormatVersion)]
                )
                return .commit
            }
            return true
        }
    }

    private nonisolated static func readContentGeneration(_ db: Database) throws -> IndexContentGeneration {
        .init(value: try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='content_generation'") ?? "")
    }

    private nonisolated static func advanceContentGeneration(in db: Database,
            to generation: IndexContentGeneration? = nil) throws {
        let next = try generation ?? readContentGeneration(db).advanced()
        try db.execute(sql: "INSERT INTO trace_meta(key,value) VALUES ('content_generation', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            arguments: [next.value])
    }

    public func storedIndexScope() throws -> IndexScope {
        #if DEBUG
        if let error = nextScopeReadError {
            nextScopeReadError = nil
            throw error
        }
        #endif
        return try pool.read(Self.readIndexScope)
    }

    private nonisolated static func readIndexScope(_ db: Database) throws -> IndexScope {
        let raw = try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='index_scope'")
        return IndexScope(rawValue: Int(raw ?? "0") ?? 0) ?? .proseOnly
    }

    public func setIndexScope(_ scope: IndexScope) throws {
        try pool.write { db in try Self.storeIndexScope(scope, in: db) }
        generationState.withLock { $0.scope = scope }
    }

    private static func storeIndexScope(_ scope: IndexScope, in db: Database) throws {
        try db.execute(
            sql: "INSERT INTO trace_meta(key, value) VALUES ('index_scope', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            arguments: [String(scope.rawValue)]
        )
    }

    public func eventCheckpoint(volumeID: String) throws -> UInt64? {
        try pool.read { db in
            let value = try String.fetchOne(
                db, sql: "SELECT event_id FROM fsevents_checkpoint WHERE volume_id=?",
                arguments: [volumeID]
            )
            return value.flatMap(UInt64.init)
        }
    }

    public func eventCheckpointRecord(volumeID: String) throws -> IndexEventCheckpoint? {
        #if DEBUG
        checkpointReadAttempts[volumeID, default: 0] += 1
        if let error = checkpointReadErrors.removeValue(forKey: volumeID) { throw error }
        if TraceTestHooks.isUITesting, TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_CHECKPOINT_READ_ONCE") {
            throw DatabaseError(resultCode: .SQLITE_BUSY, message: "checkpoint read sentinel", sql: "SELECT checkpoint_sql_sentinel")
        }
        #endif
        return try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT event_id, epoch FROM fsevents_checkpoint WHERE volume_id=?", arguments: [volumeID]),
                  let value = UInt64(row["event_id"] as String) else { return nil }
            return IndexEventCheckpoint(value: value, epoch: row["epoch"], replacingEpochs: [],
                contentGeneration: try Self.readContentGeneration(db))
        }
    }

    /// Legacy raw event IDs remain monotonic. They cannot express an ID wrap;
    /// wrap-aware clients must persist the scheduler's epoch-qualified updates
    /// with saveQualifiedEventCheckpoints instead of inferring an epoch from a
    /// smaller (possibly delayed) value.
    public func saveEventCheckpoints(_ checkpoints: [String: UInt64]) throws {
        guard !checkpoints.isEmpty else { return }
        try pool.write { db in
            for (stream, value) in checkpoints {
                let epoch = try String.fetchOne(db, sql: "SELECT epoch FROM fsevents_checkpoint WHERE volume_id=?", arguments: [stream]) ?? "legacy"
                try Self.saveCheckpoint(stream: stream, update: .init(value: value, epoch: epoch, replacingEpochs: []), in: db)
            }
        }
    }

    /// Epoch-qualified scheduler coverage rejects a late callback from a wrapped stream.
    public func saveQualifiedEventCheckpoints(_ checkpoints: [String: IndexEventCheckpoint],
                                               expectedGeneration: IndexContentGeneration? = nil) throws {
        guard !checkpoints.isEmpty else { return }
        try pool.write { db in
            let generation = try Self.readContentGeneration(db)
            if let expectedGeneration, generation != expectedGeneration { return }
            for (stream, update) in checkpoints {
                guard update.contentGeneration == nil || update.contentGeneration == generation else { continue }
                try Self.saveCheckpoint(stream: stream, update: update, in: db)
            }
        }
    }

    private static func saveCheckpoint(stream: String, update: IndexEventCheckpoint, in db: Database) throws {
        let row = try Row.fetchOne(db, sql: "SELECT event_id, epoch FROM fsevents_checkpoint WHERE volume_id=?", arguments: [stream])
        var value = update.value
        if let row {
            let epoch: String = row["epoch"]
            if epoch == update.epoch { value = max(value, UInt64(row["event_id"] as String) ?? 0) }
            else if !update.replacingEpochs.contains(epoch) { return }
        }
        try db.execute(sql: """
            INSERT INTO fsevents_checkpoint(volume_id,event_id,updated_at_ms,epoch) VALUES (?,?,?,?)
            ON CONFLICT(volume_id) DO UPDATE SET event_id=excluded.event_id,
                updated_at_ms=excluded.updated_at_ms,epoch=excluded.epoch
            """, arguments: [stream, String(value), Int64(Date().timeIntervalSince1970 * 1_000), update.epoch])
    }

    /// The last time a safety sweep completed. Recoverable per-path failures may remain queued.
    public func lastSafetyReconciliationMilliseconds() throws -> Int64? {
        try pool.read { db in
            try String.fetchOne(
                db, sql: "SELECT value FROM trace_meta WHERE key='last_safety_reconciliation_ms'"
            ).flatMap(Int64.init)
        }
    }

    /// Records a completed safety sweep, independent of durable per-path recovery state.
    public func markSafetyReconciliationComplete() throws {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO trace_meta(key, value) VALUES ('last_safety_reconciliation_ms', ?)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value
                """, arguments: [String(now)])
        }
    }

    public func clearIndex(keepingRoots: Bool = true) throws {
        try clearIndex(keepingRoots: keepingRoots, onCommitted: {})
    }

    #if DEBUG
    var resetFaultForTesting: ResetFaultForTesting?
    enum ResetFaultForTesting { case rollback, checkpoint }
    private(set) var committedResetCountForTesting = 0
    private(set) var resetAttemptCountForTesting = 0
    func setResetFaultForTesting(_ fault: ResetFaultForTesting?) { resetFaultForTesting = fault }
    #endif

    /// The callback runs synchronously at the transaction boundary, even if
    /// checkpointing later fails. It must not wait for another actor.
    func clearIndex(keepingRoots: Bool = true, scope: IndexScope? = nil,
                    onCommitted: @Sendable () -> Void) throws {
        #if DEBUG
        resetAttemptCountForTesting += 1
        let fault = resetFaultForTesting
        resetFaultForTesting = nil
        let committed = OSAllocatedUnfairLock(initialState: false)
        defer { if committed.withLock({ $0 }) { committedResetCountForTesting += 1 } }
        #endif
        let pathResetCommitted = OSAllocatedUnfairLock(initialState: false)
        defer {
            if pathResetCommitted.withLock({ $0 }) {
                nonASCIIPathCounts.removeAll()
                sourcePathCacheContext = nil
            }
        }
        let generation = contentGeneration.advanced()
        try pool.writeWithoutTransaction { db in
            try db.inTransaction {
                try Self.advanceContentGeneration(in: db, to: generation)
                try db.execute(sql: "DELETE FROM message_fts")
                try db.execute(sql: "DELETE FROM usage_daily")
                try db.execute(sql: "DELETE FROM source_file")
                try db.execute(sql: "DELETE FROM source_scan_error")
                try db.execute(sql: "DELETE FROM project")
                try db.execute(sql: "DELETE FROM fsevents_checkpoint")
                try Self.markRollupsDirty(db)
                if keepingRoots {
                    try db.execute(sql: "UPDATE source_root SET full_reconciliation_token=NULL WHERE full_reconciliation_token IS NOT NULL")
                } else {
                    try db.execute(sql: "DELETE FROM source_root")
                }
                if let scope { try Self.storeIndexScope(scope, in: db) }
                #if DEBUG
                if fault == .rollback { throw DatabaseError(resultCode: .SQLITE_BUSY) }
                #endif
                return .commit
            }
            #if DEBUG
            committed.withLock { $0 = true }
            #endif
            pathResetCommitted.withLock { $0 = true }
            generationState.withLock { $0.generation = generation; if let scope { $0.scope = scope } }
            onCommitted()
            #if DEBUG
            if fault == .checkpoint { throw DatabaseError(resultCode: .SQLITE_BUSY) }
            #endif
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// Removes indexed content for roots that are no longer configured. This runs before
    /// summaries or replacement watchers are exposed, so removed sessions cannot survive
    /// an interrupted source-folder change. A configured root absent from the database
    /// invalidates event checkpoints so it receives a fresh reconciliation after relaunch.
    @discardableResult
    public func synchronizeConfiguredRoots(_ roots: [SourceRoot]) throws -> Bool {
        let configured = Set(roots.map {
            StoredRootIdentity(agent: $0.agent.rawValue, path: $0.url.path)
        })
        let (changed, removedRoots) = try pool.writeWithoutTransaction { db in
            let stored = try Row.fetchAll(db, sql: "SELECT id, agent, path FROM source_root")
            let storedIdentities = Set(stored.map { (row: Row) -> StoredRootIdentity in
                StoredRootIdentity(agent: row["agent"], path: row["path"])
            })
            let removed = stored.compactMap { row -> Int64? in
                let rawAgent: String = row["agent"]
                guard AgentKind(rawValue: rawAgent) != nil else { return nil }
                let identity = StoredRootIdentity(agent: row["agent"], path: row["path"])
                return configured.contains(identity) ? nil : row["id"]
            }
            let hasUnregisteredRoots = !configured.subtracting(storedIdentities).isEmpty
            guard !removed.isEmpty || hasUnregisteredRoots else { return (false, [Int64]()) }
            try db.inTransaction {
                for rootID in removed {
                    try db.execute(sql: """
                        DELETE FROM message_fts WHERE rowid IN (
                            SELECT m.id FROM message m
                            JOIN source_file sf ON sf.id=m.source_file_id
                            WHERE sf.root_id=?
                        )
                        """, arguments: [rootID])
                    try db.execute(sql: "DELETE FROM source_root WHERE id=?", arguments: [rootID])
                }
                if !removed.isEmpty {
                    try db.execute(sql: "DELETE FROM usage_daily")
                    try Self.markRollupsDirty(db)
                    try deleteOrphanedProjects(db: db)
                }
                if hasUnregisteredRoots {
                    try db.execute(sql: "DELETE FROM fsevents_checkpoint")
                }
                return .commit
            }
            return (true, removed)
        }
        let removed = Set(removedRoots)
        nonASCIIPathCounts = nonASCIIPathCounts.filter { !removed.contains($0.key.rootID) }
        return changed
    }

    public func statistics() throws -> IndexStatistics {
        #if DEBUG
        statisticsReadAttempts += 1
        if let error = nextStatisticsReadError {
            nextStatisticsReadError = nil
            throw error
        }
        #endif
        let counts = try pool.read { db -> (Int, Int, Int, Int) in
            let files = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM source_file WHERE agent IN (SELECT agent FROM supported_agent)"
            ) ?? 0
            let projects = try Int.fetchOne(
                db, sql: "SELECT count(DISTINCT project_id) FROM session WHERE agent IN (SELECT agent FROM supported_agent)"
            ) ?? 0
            let sessions = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM session WHERE agent IN (SELECT agent FROM supported_agent)"
            ) ?? 0
            let messages = try Int.fetchOne(db, sql: """
                SELECT coalesce(sum(message_count), 0) FROM session
                WHERE agent IN (SELECT agent FROM supported_agent)
                """) ?? 0
            return (files, projects, sessions, messages)
        }
        let paths = [url.path, url.path + "-wal", url.path + "-shm"]
        let bytes = paths.reduce(Int64.zero) { total, path in
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            return total + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return .init(
            sourceFileCount: counts.0,
            projectCount: counts.1,
            sessionCount: counts.2,
            messageCount: counts.3,
            databaseBytes: bytes
        )
    }

    func register(root: SourceRoot) throws -> Int64 {
        try registerRootForDiscovery(root).id
    }

    func registerRootForDiscovery(_ root: SourceRoot) throws -> (id: Int64, reconciliationToken: String?) {
        try pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO source_root(agent, path, is_default, enabled)
                    VALUES (?, ?, ?, 1)
                    ON CONFLICT(agent, path) DO UPDATE SET
                        is_default=excluded.is_default, enabled=1
                    """,
                arguments: [root.agent.rawValue, root.url.path, root.isDefault]
            )
            let row = try Row.fetchOne(
                db, sql: "SELECT id, full_reconciliation_token FROM source_root WHERE agent=? AND path=?",
                arguments: [root.agent.rawValue, root.url.path]
            )!
            return (row["id"], row["full_reconciliation_token"])
        }
    }

    func rootHasBeenScanned(rootID: Int64) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT last_scan_ms IS NOT NULL FROM source_root WHERE id=?",
                arguments: [rootID]
            ) ?? false
        }
    }

    func rootHasUnresolvedRootFailure(rootID: Int64) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM source_scan_error
                              WHERE root_id=? AND relative_scope='')
                """, arguments: [rootID]) ?? false
        }
    }

    func sourceState(agent: AgentKind, path: String) throws -> IndexedSourceState? {
        return try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT \(Self.sourceStateSelection)
                FROM source_file sf
                WHERE sf.agent=? AND sf.path=?
                """, arguments: [agent.rawValue, path]) else {
                return nil
            }
            return sourceState(from: row)
        }
    }

    func movableSourceState(device: UInt64, inode: UInt64, agent: AgentKind,
                            format: SourceFormat, targetPath: String) throws -> IndexedSourceState? {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT \(Self.sourceStateSelection)
                    FROM source_file sf
                    WHERE sf.dev=? AND sf.inode=? AND sf.agent=? AND sf.format=?
                        AND sf.is_placeholder=0
                    ORDER BY sf.id
                    """,
                arguments: [Int64(bitPattern: device), Int64(bitPattern: inode),
                            agent.rawValue, format.rawValue]
            )
            let target = TraceFileIO.canonicalPath(targetPath)
            return rows.map(sourceState(from:)).first {
                !FileManager.default.fileExists(atPath: $0.path)
                    || (!target.isCaseSensitive && $0.path != targetPath
                        && TraceFileIO.canonicalPath($0.path).comparisonKey == target.comparisonKey)
            }
        }
    }

    private func sourceState(from row: Row) -> IndexedSourceState {
        IndexedSourceState(
            id: row["id"],
            rootID: row["root_id"],
            agent: AgentKind(rawValue: row["agent"])!,
            format: SourceFormat(rawValue: row["format"])!,
            path: row["path"],
            device: UInt64(bitPattern: row["dev"] as Int64),
            inode: UInt64(bitPattern: row["inode"] as Int64),
            size: row["size"],
            modificationNanoseconds: row["mtime_ns"],
            scannedBytes: row["scanned_bytes"],
            headHash: row["head_hash"],
            headLength: row["head_length"],
            contentGeneration: row["content_generation"],
            contentSessionID: row["content_session_id"],
            metadataSessionID: row["metadata_session_id"],
            fallbackTimestampMilliseconds: row["fallback_ts"],
            lastValidTimestampMilliseconds: row["last_valid_ts"],
            isPlaceholder: row["is_placeholder"],
            lastError: row["last_error"],
            hadRecordedError: row["had_recorded_error"]
        )
    }

    func createSource(
        rootID: Int64,
        file: DiscoveredSourceFile,
        fingerprint: SourceFingerprint
    ) throws -> Int64 {
        try changingSourcePaths { db in
            try db.execute(
                sql: """
                    INSERT INTO source_file(root_id, agent, format, path, dev, inode, size, mtime_ns, scanned_bytes, head_hash, head_length)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                    """,
                arguments: [
                    rootID, file.agent.rawValue, file.format.rawValue, file.url.path,
                    Int64(bitPattern: fingerprint.device), Int64(bitPattern: fingerprint.inode),
                    fingerprint.size, fingerprint.modificationNanoseconds,
                    fingerprint.headHash, fingerprint.headLength,
                ]
            )
            return (db.lastInsertedRowID, [db.lastInsertedRowID])
        }
    }

    // The source row owns move proof. Its foreign key and content generation
    // prevent deletion/recreation or content replacement from authorizing reuse.
    private struct Relocation: Sendable {
        let sourceID: Int64
        let generation: IndexContentGeneration
        let target: SessionNavigationReference
    }

    private nonisolated func recordRelocation(sourceID: Int64,
                                              in db: Database) throws {
        let generation = try Self.readContentGeneration(db)
        try db.execute(sql: """
            INSERT INTO source_move_alias(generation, agent, prior_root, prior_path,
                external_id, source_file_id, source_generation)
            SELECT ?, s.agent, r.path, sf.path, s.external_id, sf.id, sf.content_generation
            FROM session s JOIN source_file sf ON sf.id=s.source_file_id
            JOIN source_root r ON r.id=sf.root_id WHERE sf.id=?
            ON CONFLICT(generation, agent, prior_root, prior_path, external_id) DO UPDATE SET
                source_file_id=excluded.source_file_id, source_generation=excluded.source_generation
            """, arguments: [generation.value, sourceID])
    }

    private nonisolated func relocation(for reference: SessionNavigationReference,
        generation: IndexContentGeneration, in db: Database) throws -> Relocation? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT sf.id, sf.path, r.path AS root
            FROM source_move_alias a JOIN source_file sf ON sf.id=a.source_file_id
            JOIN source_root r ON r.id=sf.root_id
            WHERE a.generation=? AND a.agent=? AND a.prior_root=? AND a.prior_path=?
                AND a.external_id=? AND sf.agent=a.agent AND sf.content_generation=a.source_generation
            """, arguments: [generation.value, reference.agent, reference.root, reference.path, reference.externalSessionID]) else { return nil }
        return Relocation(sourceID: row["id"], generation: generation,
            target: .init(agent: reference.agent, root: row["root"], path: row["path"],
                externalSessionID: reference.externalSessionID, anchorSourceKey: nil, anchorExternalID: nil))
    }

    private nonisolated func matchesReference(_ expected: SessionNavigationReference,
        current: SessionNavigationReference?, sessionID: Int64, generation: IndexContentGeneration,
        in db: Database) throws -> Bool {
        guard let current else { return false }
        if expected.representsSameSession(as: current) { return true }
        guard let move = try relocation(for: expected, generation: generation, in: db),
              move.target.representsSameSession(as: current) else { return false }
        return try Int64.fetchOne(db, sql: "SELECT source_file_id FROM session WHERE id=?",
            arguments: [sessionID]) == move.sourceID
    }

    func moveSource(id: Int64, rootID: Int64, path: String) throws {
        try changingSourcePaths(ids: [id]) { db in
            try recordRelocation(sourceID: id, in: db)
            try db.execute(
                sql: "UPDATE source_file SET root_id=?, path=? WHERE id=?",
                arguments: [rootID, path, id]
            )
            return ((), [])
        }
    }

    func replacePlaceholderWithMovedSource(placeholderID: Int64, movedID: Int64,
                                           rootID: Int64, path: String) throws {
        try changingSourcePaths(ids: [placeholderID, movedID]) { db in
            try db.execute(sql: "DELETE FROM source_file WHERE id=? AND is_placeholder=1",
                           arguments: [placeholderID])
            guard db.changesCount == 1 else { throw SessionSourceError.malformedRecord("source placeholder changed") }
            try recordRelocation(sourceID: movedID, in: db)
            try db.execute(sql: "UPDATE source_file SET root_id=?, path=? WHERE id=?",
                           arguments: [rootID, path, movedID])
            return ((), [])
        }
    }

    func promotePlaceholder(id: Int64, rootID: Int64, file: DiscoveredSourceFile,
                            fingerprint: SourceFingerprint) throws {
        try changingSourcePaths(ids: [id]) { db in
            try db.execute(sql: """
                UPDATE source_file SET root_id=?, agent=?, format=?, is_placeholder=0,
                    dev=?, inode=?, size=?, mtime_ns=?, scanned_bytes=0, head_hash=?, head_length=?, fallback_ts=NULL, last_valid_ts=NULL
                WHERE id=? AND is_placeholder=1
                """, arguments: [
                    rootID, file.agent.rawValue, file.format.rawValue,
                    Int64(bitPattern: fingerprint.device), Int64(bitPattern: fingerprint.inode),
                    fingerprint.size, fingerprint.modificationNanoseconds,
                    fingerprint.headHash, fingerprint.headLength, id,
                ])
            guard db.changesCount == 1 else { throw SessionSourceError.malformedRecord("source placeholder changed") }
            return ((), [])
        }
    }

    // SQLite reports commits on other connections, but not our own writer.
    // Two coordinators sharing this actor can interleave during discovery or
    // ingestion. Neither can then rely on absence until a fresh pass. Never
    // hold a database transaction or a permit across a progress callback.
    private var activeDiscoveries: Set<UUID> = []
    private var exclusiveDiscovery: WriterVersion?

    func beginDiscovery(_ passID: UUID) throws {
        exclusiveDiscovery = activeDiscoveries.isEmpty
            ? try pool.writeWithoutTransaction { try WriterVersion($0) } : nil
        activeDiscoveries.insert(passID)
    }

    func endDiscovery(_ passID: UUID) {
        activeDiscoveries.remove(passID)
        if activeDiscoveries.isEmpty { exclusiveDiscovery = nil }
    }

    enum RemovalResult: Sendable { case removed, alreadyAbsent, stale }

    func removeMissingSource(_ candidate: IndexedSourcePath, for request: ScanRequest) throws -> RemovalResult {
        guard let generation = request.generation, let revision = candidate.revision else { throw CancellationError() }
        let discovery = activeDiscoveries.contains(request.passID) ? exclusiveDiscovery : nil
        return try changingSourcePaths(ids: [candidate.id]) { db in
            try Task.checkCancellation()
            guard try Self.readContentGeneration(db) == generation else { throw CancellationError() }
            let matches = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM source_file f JOIN source_root r ON r.id=f.root_id
                    WHERE f.id=? AND f.root_id=? AND f.agent=? AND f.path=? COLLATE BINARY
                      AND r.agent=f.agent AND r.path=? COLLATE BINARY AND r.enabled=1
                      AND f.dev=? AND f.inode=? AND f.content_generation=? AND f.scanned_bytes=?
                )
                """, arguments: [candidate.id, request.databaseRootID, request.agent.rawValue, candidate.path,
                                 request.root.url.path, revision.device, revision.inode,
                                 revision.contentGeneration, revision.scannedBytes])
            // A vanished row is a no-op only if neither the ID nor its
            // agent/path has been reused and the requested root is still valid.
            if matches == false, candidate.rootID == request.databaseRootID,
               try Bool.fetchOne(db, sql: """
                   SELECT EXISTS (
                       SELECT 1 FROM source_root WHERE id=? AND agent=? AND path=? COLLATE BINARY AND enabled=1
                   ) AND NOT EXISTS (
                       SELECT 1 FROM source_file WHERE id=? OR (agent=? AND path=? COLLATE BINARY)
                   )
                   """, arguments: [request.databaseRootID, request.agent.rawValue, request.root.url.path,
                                    candidate.id, request.agent.rawValue, candidate.path]) == true {
                return (.alreadyAbsent, [])
            }
            guard candidate.rootID == request.databaseRootID, matches == true,
                  let discovery, try WriterVersion(db) == discovery else {
                // Invalidate the earlier observation durably, even if this was a
                // leaf request. A stale pass cannot finish the new token.
                try db.execute(sql: """
                    UPDATE source_root SET full_reconciliation_token=?
                    WHERE id=? AND agent=? AND path=? COLLATE BINARY AND enabled=1
                    """, arguments: [UUID().uuidString, request.databaseRootID,
                                     request.agent.rawValue, request.root.url.path])
                return (.stale, [])
            }
            try deleteSourceRow(id: candidate.id, in: db)
            return (.removed, [])
        }
    }

    func deleteSource(id: Int64) throws {
        try changingSourcePaths(ids: [id]) { db in
            try deleteSourceRow(id: id, in: db)
            return ((), [])
        }
    }

    private func deleteSourceRow(id: Int64, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM message_fts WHERE rowid IN (SELECT id FROM message WHERE source_file_id=?)",
            arguments: [id]
        )
        try db.execute(sql: "DELETE FROM usage_daily")
        try db.execute(sql: "DELETE FROM source_file WHERE id=?", arguments: [id])
        try Self.markRollupsDirty(db)
        try deleteOrphanedProjects(db: db)
        try db.execute(sql: "DELETE FROM source_move_alias WHERE source_file_id=?", arguments: [id])
    }

    func deleteSource(agent: AgentKind, path: String) throws {
        if let state = try sourceState(agent: agent, path: path) {
            try deleteSource(id: state.id)
        }
    }

    func replaceSourceContents(id: Int64) throws {
        try pool.writeWithoutTransaction { db in
            try db.inTransaction {
                try db.execute(
                    sql: "DELETE FROM message_fts WHERE rowid IN (SELECT id FROM message WHERE source_file_id=?)",
                    arguments: [id]
                )
                try db.execute(sql: "DELETE FROM usage_daily")
                try db.execute(sql: "DELETE FROM session WHERE source_file_id=?", arguments: [id])
                try Self.markRollupsDirty(db)
                try deleteOrphanedProjects(db: db)
                try db.execute(
                    sql: "UPDATE source_file SET scanned_bytes=0, metadata_revision=NULL, content_session_id=NULL, metadata_session_id=NULL, fallback_ts=NULL, last_valid_ts=NULL, content_generation=content_generation+1 WHERE id=?",
                    arguments: [id]
                )
                try db.execute(sql: "DELETE FROM source_move_alias WHERE source_file_id=?", arguments: [id])
                return .commit
            }
        }
    }

    func insert(record: ParsedRecord, sourceFileID: Int64, scope: IndexScope) throws {
        try insert(records: [record], sourceFileID: sourceFileID, scope: scope)
    }

    func insert(
        records: [ParsedRecord], sourceFileID: Int64, scope: IndexScope,
        checkpoint: Int64? = nil, contentSessionID: String? = nil,
        readContext: SourceReadContext? = nil
    ) throws {
        try pool.writeWithoutTransaction { db in
            try db.inTransaction {
                try insert(records: records, sourceFileID: sourceFileID, scope: scope, db: db)
                if let checkpoint, let readContext {
                    try db.execute(
                        sql: "UPDATE source_file SET scanned_bytes=?, content_session_id=?, fallback_ts=coalesce(?, fallback_ts), last_valid_ts=? WHERE id=?",
                        arguments: [checkpoint, contentSessionID, readContext.fallbackTimestampMilliseconds,
                                    readContext.lastValidTimestampMilliseconds, sourceFileID]
                    )
                } else if let checkpoint {
                    try db.execute(
                        sql: "UPDATE source_file SET scanned_bytes=?, content_session_id=? WHERE id=?",
                        arguments: [checkpoint, contentSessionID, sourceFileID]
                    )
                }
                return .commit
            }
        }
    }

    func replaceSnapshotContents(
        id: Int64,
        records: [ParsedRecord],
        scope: IndexScope,
        fingerprint: SourceFingerprint,
        scannedBytes: Int64,
        readContext: SourceReadContext? = nil
    ) throws {
        try pool.writeWithoutTransaction { db in
            try db.inTransaction {
                try db.execute(
                    sql: "DELETE FROM message_fts WHERE rowid IN (SELECT id FROM message WHERE source_file_id=?)",
                    arguments: [id]
                )
                try db.execute(sql: "DELETE FROM usage_daily")
                try db.execute(sql: "DELETE FROM session WHERE source_file_id=?", arguments: [id])
                try Self.markRollupsDirty(db)
                try deleteOrphanedProjects(db: db)
                try insert(records: records, sourceFileID: id, scope: scope, db: db)
                try db.execute(
                    sql: "UPDATE source_file SET metadata_revision=NULL, content_session_id=NULL, metadata_session_id=NULL, fallback_ts=?, last_valid_ts=?, content_generation=content_generation+1 WHERE id=?",
                    arguments: [readContext?.fallbackTimestampMilliseconds,
                                readContext?.lastValidTimestampMilliseconds, id]
                )
                try updateSource(
                    id: id,
                    fingerprint: fingerprint,
                    scannedBytes: scannedBytes,
                    error: nil,
                    db: db
                )
                try db.execute(sql: "DELETE FROM source_move_alias WHERE source_file_id=?", arguments: [id])
                return .commit
            }
        }
    }

    private func insert(
        records: [ParsedRecord],
        sourceFileID: Int64,
        scope: IndexScope,
        db: Database
    ) throws {
        let agent = sourceAgent(sourceFileID, db: db)
        for record in records {
            try Task.checkCancellation()
            switch record {
            case .message(let message):
                try insert(message: message, sourceFileID: sourceFileID, scope: scope, db: db)
            case .usage(let parsed):
                let session = try upsertSession(
                    externalID: parsed.sessionExternalID,
                    cwd: parsed.cwd,
                    timestamp: parsed.timestampMilliseconds,
                    agent: agent,
                    sourceFileID: sourceFileID,
                    db: db
                )
                try insertUsage(
                    parsed.usage,
                    sourceKey: parsed.sourceKey,
                    timestamp: parsed.timestampMilliseconds,
                    sidechain: parsed.isSidechain,
                    sessionID: session.id,
                    projectID: session.projectID,
                    sourceFileID: sourceFileID,
                    agent: agent,
                    db: db
                )
            case .event(let event):
                let session = try upsertSession(
                    externalID: event.sessionExternalID,
                    cwd: event.cwd,
                    timestamp: event.timestampMilliseconds,
                    agent: agent,
                    sourceFileID: sourceFileID,
                    db: db
                )
                try db.execute(sql: "UPDATE session SET had_error=1 WHERE id=?", arguments: [session.id])
                try storeFailure(
                    sessionID: session.id, sourceKey: event.sourceKey, timestamp: event.timestampMilliseconds,
                    kind: event.kind.rawValue, toolName: nil,
                    detail: event.detail ?? "The source recorded a \(event.kind.rawValue) turn without an explanation.",
                    locator: event.locator, db: db
                )
            case .sessionContext, .timestampContext:
                break
            case .checkpoint(let offset):
                try db.execute(sql: "UPDATE source_file SET scanned_bytes=? WHERE id=?", arguments: [offset, sourceFileID])
            }
        }
    }

    private func sourceAgent(_ sourceFileID: Int64, db: Database) -> AgentKind {
        let raw = (try? String.fetchOne(db, sql: "SELECT agent FROM source_file WHERE id=?", arguments: [sourceFileID])) ?? nil
        return AgentKind(rawValue: raw ?? "") ?? .claudeCode
    }

    private func insert(
        message: ParsedMessage,
        sourceFileID: Int64,
        scope: IndexScope,
        db: Database
    ) throws {
        if try Int64.fetchOne(
            db,
            sql: "SELECT id FROM message WHERE source_file_id=? AND source_key=?",
            arguments: [sourceFileID, message.sourceKey]
        ) != nil { return }

        let agent = sourceAgent(sourceFileID, db: db)
        let session = try upsertSession(
            externalID: message.sessionExternalID,
            cwd: message.cwd,
            timestamp: message.timestampMilliseconds,
            agent: agent,
            sourceFileID: sourceFileID,
            db: db
        )
        let nextSequence = (try Int.fetchOne(
            db,
            sql: "SELECT max(seq) + 1 FROM message WHERE session_id=?",
            arguments: [session.id]
        )) ?? 0
        let messageID = try nextMessageID(timestamp: message.timestampMilliseconds, db: db)
        let preview = JSONHelpers.normalizedPreview(message.sections.preferredPreview)
        let toolSummary = message.sections.toolInvocation.isEmpty
            ? nil
            : JSONHelpers.normalizedPreview(message.sections.toolInvocation)

        try db.execute(
            sql: """
                INSERT INTO message(
                    id, source_file_id, session_id, source_key, seq, external_uuid, role, ts,
                    loc_kind, loc_offset, loc_length, loc_key, char_count, prefix, tool_summary,
                    tool_name, is_sidechain, has_error, section_flags
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                messageID, sourceFileID, session.id, message.sourceKey, nextSequence,
                message.externalID, message.role.rawValue, message.timestampMilliseconds,
                message.locator.kind.rawValue, message.locator.offset, message.locator.length,
                message.locator.key, message.sections.preferredPreview.count, preview, toolSummary,
                message.toolName, message.isSidechain, message.hasError, message.sections.flags,
            ]
        )

        let indexedText = message.sections.indexedText(for: scope)
        if !indexedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try db.execute(
                sql: "INSERT INTO message_fts(rowid, body) VALUES (?, ?)",
                arguments: [messageID, indexedText]
            )
        }

        try db.execute(
            sql: """
                UPDATE session
                SET started_at=min(started_at, ?),
                    last_activity_at=max(last_activity_at, ?),
                    message_count=message_count+1,
                    title=CASE WHEN title IS NULL AND ?='user' AND ?<>'' THEN ? ELSE title END,
                    had_error=max(had_error, ?)
                WHERE id=?
                """,
            arguments: [
                message.timestampMilliseconds, message.timestampMilliseconds,
                message.role.rawValue, preview, preview, message.hasError, session.id,
            ]
        )

        if message.hasError {
            try storeFailure(
                sessionID: session.id, sourceKey: message.sourceKey, timestamp: message.timestampMilliseconds,
                kind: message.toolName == nil && message.sections.toolOutput.isEmpty ? "failed message" : "failed tool",
                toolName: message.toolName,
                detail: message.sections.toolOutput.isEmpty ? message.sections.prose : message.sections.toolOutput,
                locator: message.locator, db: db
            )
        }
        if let usage = message.usage {
            try insertUsage(
                usage,
                sourceKey: "message:\(message.sourceKey)",
                timestamp: message.timestampMilliseconds,
                sidechain: message.isSidechain,
                sessionID: session.id,
                projectID: session.projectID,
                sourceFileID: sourceFileID,
                agent: agent,
                db: db
            )
        }
    }

    private func storeFailure(
        sessionID: Int64, sourceKey: String, timestamp: Int64, kind: String,
        toolName: String?, detail: String, locator: RecordLocator?, db: Database
    ) throws {
        try db.execute(sql: """
            INSERT OR REPLACE INTO session_failure(session_id, source_key, ts, kind, tool_name, detail, locator)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [sessionID, sourceKey, timestamp, kind, toolName,
                String(detail.prefix(4_000)), try locator.map { try JSONEncoder().encode($0) }])
        try db.execute(sql: "UPDATE session SET error_revision=error_revision+1 WHERE id=?", arguments: [sessionID])
    }

    public func failures(sessionID: Int64) throws -> [SessionFailure] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM session_failure WHERE session_id=? ORDER BY ts DESC", arguments: [sessionID]).map { row in
                let data: Data? = row["locator"]
                return SessionFailure(timestampMilliseconds: row["ts"], kind: row["kind"],
                    toolName: row["tool_name"], detail: row["detail"],
                    locator: data.flatMap { try? JSONDecoder().decode(RecordLocator.self, from: $0) })
            }
        }
    }

    public func needsLegacyFailureScan(sessionID: Int64) throws -> Bool {
        try pool.read { db in
            let hasLegacyMessages = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM message WHERE session_id=? AND section_flags IS NULL
                )
                """, arguments: [sessionID]) ?? false
            if hasLegacyMessages { return true }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM session s
                    WHERE s.id=? AND s.had_error=1
                      AND NOT EXISTS(SELECT 1 FROM message WHERE session_id=s.id)
                      AND NOT EXISTS(SELECT 1 FROM session_failure WHERE session_id=s.id)
                )
                """, arguments: [sessionID]) ?? false
        }
    }

    private func upsertSession(
        externalID: String,
        cwd: String,
        timestamp: Int64,
        agent: AgentKind,
        sourceFileID: Int64,
        db: Database
    ) throws -> (id: Int64, projectID: Int64) {
        let project = ProjectCanonicalizer.canonicalProject(for: cwd)
        try db.execute(
            sql: """
                INSERT INTO project(canonical_key, root_path, display_name)
                VALUES (?, ?, ?)
                ON CONFLICT(canonical_key) DO UPDATE SET root_path=excluded.root_path, display_name=excluded.display_name
                """,
            arguments: [project.key, project.path, project.name]
        )
        let projectID = try Int64.fetchOne(db, sql: "SELECT id FROM project WHERE canonical_key=?", arguments: [project.key])!
        try db.execute(
            sql: """
                INSERT INTO session(project_id, source_file_id, agent, external_id, started_at, last_activity_at, message_count)
                VALUES (?, ?, ?, ?, ?, ?, 0)
                ON CONFLICT(source_file_id, external_id) DO UPDATE SET
                    project_id=excluded.project_id,
                    started_at=min(session.started_at, excluded.started_at),
                    last_activity_at=max(session.last_activity_at, excluded.last_activity_at)
                """,
            arguments: [projectID, sourceFileID, agent.rawValue, externalID, timestamp, timestamp]
        )
        let sessionID = try Int64.fetchOne(
            db,
            sql: "SELECT id FROM session WHERE source_file_id=? AND external_id=?",
            arguments: [sourceFileID, externalID]
        )!
        return (sessionID, projectID)
    }

    private func insertUsage(
        _ usage: UsageObservation,
        sourceKey: String,
        timestamp: Int64,
        sidechain: Bool,
        sessionID: Int64,
        projectID: Int64,
        sourceFileID: Int64,
        agent: AgentKind,
        db: Database
    ) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO usage_observation(
                    source_file_id, session_id, project_id, source_key, agent, dedupe_key, ts, model,
                    input_tokens, output_tokens, cache_write_tokens, cache_read_tokens,
                    reasoning_tokens, is_sidechain
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                sourceFileID, sessionID, projectID, sourceKey, agent.rawValue, usage.dedupeKey,
                timestamp, usage.model, usage.inputTokens, usage.outputTokens,
                usage.cacheWriteTokens, usage.cacheReadTokens, usage.reasoningTokens, sidechain,
            ]
        )
        if db.changesCount > 0 { try Self.markRollupsDirty(db) }
    }

    private func nextMessageID(timestamp: Int64, db: Database) throws -> Int64 {
        let maximumTimestamp = Int64.max >> 20
        let safeTimestamp = max(0, min(timestamp, maximumTimestamp))
        let base = safeTimestamp << 20
        let upper = base | ((1 << 20) - 1)
        let current = try Int64.fetchOne(
            db,
            sql: "SELECT max(id) FROM message WHERE id BETWEEN ? AND ?",
            arguments: [base, upper]
        )
        guard let current else { return base }
        if current < upper { return current + 1 }
        // Timestamp bits are an ordering optimization, not the event date. Keep
        // saturated buckets indexable without changing ts or existing bookmarks.
        let overflow = try Int64.fetchOne(db, sql: "SELECT max(id) FROM message WHERE id < 0")
        let next = overflow.map { $0 + 1 } ?? Int64.min
        guard next < 0 else { throw IndexDatabaseError.timestampCollisionLimit }
        return next
    }

    func finishSource(id: Int64, fingerprint: SourceFingerprint, scannedBytes: Int64, error: String? = nil) throws {
        try pool.writeWithoutTransaction { db in
            try db.inTransaction {
                try updateSource(id: id, fingerprint: fingerprint, scannedBytes: scannedBytes, error: error, db: db)
                return .commit
            }
        }
    }

    private func updateSource(
        id: Int64,
        fingerprint: SourceFingerprint,
        scannedBytes: Int64,
        error: String?,
        db: Database
    ) throws {
        try db.execute(
            sql: """
                UPDATE source_file
                SET dev=?, inode=?, size=?, mtime_ns=?, scanned_bytes=?, head_hash=?, head_length=?, last_error=coalesce(?, last_error)
                WHERE id=?
                """,
            arguments: [
                Int64(bitPattern: fingerprint.device), Int64(bitPattern: fingerprint.inode),
                fingerprint.size, fingerprint.modificationNanoseconds, scannedBytes,
                fingerprint.headHash, fingerprint.headLength, error, id,
            ]
        )
        try db.execute(
            sql: """
                INSERT INTO adapter_health(source_file_id, last_success_ms, last_error, error_count)
                VALUES (?, ?, ?, CASE WHEN ? IS NULL THEN 0 ELSE 1 END)
                ON CONFLICT(source_file_id) DO UPDATE SET
                    last_success_ms=excluded.last_success_ms,
                    last_error=coalesce(excluded.last_error, adapter_health.last_error),
                    error_count=CASE WHEN excluded.last_error IS NULL THEN adapter_health.error_count ELSE adapter_health.error_count + 1 END
                """,
            arguments: [id, Int64(Date().timeIntervalSince1970 * 1_000), error, error]
        )
    }

    private func deleteOrphanedProjects(db: Database) throws {
        try db.execute(sql: "DELETE FROM project WHERE NOT EXISTS (SELECT 1 FROM session WHERE session.project_id=project.id) AND NOT EXISTS (SELECT 1 FROM usage_observation WHERE usage_observation.project_id=project.id)")
    }

    func recordSourceError(file: DiscoveredSourceFile, rootID: Int64, error: String) throws {
        try changingSourcePaths(matching: { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM source_file WHERE agent=? AND path=?",
                arguments: [file.agent.rawValue, file.url.path]).map { [$0] } ?? []
        }) { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO source_file(
                    root_id, agent, format, path, dev, inode, size, mtime_ns,
                    scanned_bytes, head_hash, head_length, is_placeholder
                ) VALUES (?, ?, ?, ?, 0, 0, 0, 0, 0, ?, 0, 1)
                """, arguments: [rootID, file.agent.rawValue, file.format.rawValue,
                                 file.url.path, Data()])
            let id = try Int64.fetchOne(
                db, sql: "SELECT id FROM source_file WHERE agent=? AND path=?",
                arguments: [file.agent.rawValue, file.url.path]
            )
            guard let id else {
                throw SessionSourceError.malformedRecord(
                    "could not persist source error for \(file.agent.rawValue):\(file.url.path)"
                )
            }
            try db.execute(
                sql: "UPDATE source_file SET root_id=?, last_error=? WHERE id=?",
                arguments: [rootID, error, id]
            )
            try db.execute(
                sql: """
                    INSERT INTO adapter_health(source_file_id, last_error, error_count)
                    VALUES (?, ?, 1)
                    ON CONFLICT(source_file_id) DO UPDATE SET last_error=excluded.last_error, error_count=adapter_health.error_count+1
                    """,
                arguments: [id, error]
            )
            return ((), [id])
        }
    }

    func clearSourceError(agent: AgentKind, path: String) throws -> Bool {
        try pool.write { db in
            guard let id = try Int64.fetchOne(db, sql: """
                SELECT sf.id FROM source_file sf
                LEFT JOIN adapter_health ah ON ah.source_file_id=sf.id
                WHERE sf.agent=? AND sf.path=?
                    AND (sf.last_error IS NOT NULL OR ah.last_error IS NOT NULL)
                """, arguments: [agent.rawValue, path]) else { return false }
            try db.execute(sql: "UPDATE source_file SET last_error=NULL WHERE id=?", arguments: [id])
            try db.execute(sql: "UPDATE adapter_health SET last_error=NULL WHERE source_file_id=?", arguments: [id])
            return true
        }
    }

    public func unresolvedSourceFailureCounts() throws -> SourceFailureCounts {
        #if DEBUG
        if let error = nextFailureCountsError {
            nextFailureCountsError = nil
            throw error
        }
        #endif
        return try pool.read { db in
            let files = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM source_file
                WHERE last_error IS NOT NULL
                    AND agent IN (SELECT agent FROM supported_agent)
                """) ?? 0
            let discovery = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM source_scan_error e
                JOIN source_root r ON r.id=e.root_id
                WHERE r.agent IN (SELECT agent FROM supported_agent)
                """) ?? 0
            return .init(fileFailures: files, discoveryFailures: discovery)
        }
    }

    public func unresolvedRecoveryWork() throws -> IndexRecoveryWork {
        let snapshot = try pool.read { db -> (Set<String>, [StoredRecoveryRow]) in
            let files = try Set(Row.fetchAll(
                db, sql: """
                    SELECT agent, path FROM source_file
                    WHERE last_error IS NOT NULL
                        AND agent IN (SELECT agent FROM supported_agent)
                    """
            ).map { $0["path"] as String })
            let rows = try Row.fetchAll(db, sql: """
                SELECT e.root_id, e.relative_scope, r.agent, r.path, r.is_default
                FROM source_scan_error e
                JOIN source_root r ON r.id=e.root_id
                WHERE r.agent IN (SELECT agent FROM supported_agent)
                UNION
                SELECT r.id AS root_id, '' AS relative_scope, r.agent, r.path, r.is_default
                FROM source_root r
                WHERE r.enabled=1 AND r.full_reconciliation_token IS NOT NULL
                    AND r.agent IN (SELECT agent FROM supported_agent)
                """).map { row in
                StoredRecoveryRow(
                    rootID: row["root_id"], relativeScope: row["relative_scope"],
                    agent: row["agent"], rootPath: row["path"],
                    isDefault: row["is_default"]
                )
            }
            return (files, rows)
        }
        var roots: [Int64: SourceRoot] = [:]
        var scopes: Set<String> = []
        for row in snapshot.1 {
            let root: SourceRoot
            if let cached = roots[row.rootID] {
                root = cached
            } else {
                guard let agent = AgentKind(rawValue: row.agent) else {
                    continue
                }
                root = SourceRoot(
                    agent: agent, url: URL(fileURLWithPath: row.rootPath),
                    isDefault: row.isDefault
                )
                roots[row.rootID] = root
            }
            guard let scope = root.scope(forRelativePath: row.relativeScope) else {
                // A malformed row is recovered conservatively by scanning the
                // whole known root. The successful replacement removes it.
                scopes.insert(root.rootScope.scanPath.path)
                continue
            }
            scopes.insert(scope.scanPath.path)
        }
        return .init(filePaths: snapshot.0, reconciliationPaths: scopes)
    }

    func replaceDiscoveryErrors(
        _ replacements: [DiscoveryErrorReplacement], requiringFullReconciliation: Set<Int64> = [],
        expectedGeneration: IndexContentGeneration? = nil
    ) throws {
        guard !replacements.isEmpty || !requiringFullReconciliation.isEmpty else { return }
        try pool.write { db in
            if let expectedGeneration, try Self.readContentGeneration(db) != expectedGeneration {
                throw CancellationError()
            }
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            for replacement in replacements {
                if let referenceScope = replacement.scannedScopes.first {
                    let existing = try Row.fetchAll(
                        db, sql: "SELECT id, relative_scope FROM source_scan_error WHERE root_id=?",
                        arguments: [replacement.rootID]
                    )
                    for row in existing {
                        let scopePath: String = row["relative_scope"]
                        let errorID: Int64 = row["id"]
                        guard let errorScope = RootRelativeScope(
                            persistedPath: scopePath,
                            caseSensitive: referenceScope.isCaseSensitive
                        ) else {
                            try db.execute(
                                sql: "DELETE FROM source_scan_error WHERE id=?",
                                arguments: [errorID]
                            )
                            continue
                        }
                        if replacement.scannedScopes.contains(where: { $0.contains(errorScope) }) {
                            try db.execute(
                                sql: "DELETE FROM source_scan_error WHERE id=?",
                                arguments: [errorID]
                            )
                        }
                    }
                }
                for entry in replacement.failures {
                    try db.execute(sql: """
                        INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                        VALUES (?, ?, ?, ?)
                        ON CONFLICT(root_id, relative_scope) DO UPDATE SET
                            error=excluded.error, updated_at_ms=excluded.updated_at_ms
                        """, arguments: [
                            replacement.rootID, entry.relativeScope.path,
                            entry.failure.message, now,
                        ])
                }
                if !replacement.scannedScopes.isEmpty {
                    try db.execute(
                        sql: "UPDATE source_root SET last_scan_ms=?, last_error=NULL WHERE id=?",
                        arguments: [now, replacement.rootID]
                    )
                }
            }
            for rootID in requiringFullReconciliation {
                try db.execute(sql: "UPDATE source_root SET full_reconciliation_token=? WHERE id=?",
                    arguments: [UUID().uuidString, rootID])
            }
        }
    }

    // A token replaced after discovery belongs to a newer observation.
    // Return rejected roots so callers also withhold execution coverage.
    func completeRootReconciliation(_ completed: [Int64: String], generation: IndexContentGeneration) throws -> Set<Int64> {
        guard !completed.isEmpty else { return [] }
        return try pool.write { db in
            try Task.checkCancellation()
            guard try Self.readContentGeneration(db) == generation else { throw CancellationError() }
            var rejected: Set<Int64> = []
            for (rootID, token) in completed {
                try db.execute(sql: "UPDATE source_root SET full_reconciliation_token=NULL WHERE id=? AND full_reconciliation_token=?",
                    arguments: [rootID, token])
                if db.changesCount != 1 { rejected.insert(rootID) }
            }
            return rejected
        }
    }

    // Compatibility for internal callers with one captured policy. No filesystem
    // lookup is needed to qualify a stored path or a prepared scope.
    func paths(agent: AgentKind, rootID: Int64, scopes: [String]?, caseSensitive: Bool) throws -> [IndexedSourcePath] {
        try paths(agent: agent, rootID: rootID, capturedScopes: scopes?.map {
            TraceFileIO.CanonicalPath(path: $0,
                comparisonKey: TraceFileIO.comparisonKey($0, caseSensitive: caseSensitive),
                isCaseSensitive: caseSensitive)
        })
    }

    // Binary ranges find literal sensitive paths. One query-local matcher
    // handles canonical equivalence and insensitive scopes without O(rows*scopes)
    // callbacks or resolving a stored path against today's filesystem.
    func paths(agent: AgentKind, rootID: Int64, capturedScopes: [TraceFileIO.CanonicalPath]?) throws -> [IndexedSourcePath] {
        if let capturedScopes, capturedScopes.isEmpty { return [] }
        let scopes = capturedScopes.map { Array(Set($0)).sorted { $0.path < $1.path } }
        let matcher = scopes.map(ReconciliationScopeMatcher.init)
        let onlyASCII = scopes?.allSatisfy { $0.isCaseSensitive && $0.path.utf8.allSatisfy { $0 < 128 } } == true
        let functions = reconciliationFunctions
        let readRows: @Sendable (Database, Bool) throws -> [IndexedSourcePath] = { db, skipFallback in
            guard try Int64.fetchOne(db, sql: "SELECT id FROM source_root WHERE id=? AND agent=?", arguments: [rootID, agent.rawValue]) != nil else { return [] }
            var rows: [Row] = [], seen: Set<Int64> = []
            let base = """
                SELECT id, root_id, path, dev, inode, content_generation, scanned_bytes
                FROM source_file WHERE agent=? AND root_id=?
                """
            func collect(_ suffix: String, _ arguments: StatementArguments) throws {
                for row in try Row.fetchAll(db, sql: base + suffix, arguments: arguments) {
                    if seen.insert(row["id"]).inserted { rows.append(row) }
                }
            }
            if let scopes, let matcher {
                let binary = scopes.filter(\.isCaseSensitive)
                for offset in stride(from: 0, to: binary.count, by: 128) {
                    var predicates: [String] = [], arguments: StatementArguments = [agent.rawValue, rootID]
                    for scope in binary[offset..<min(offset + 128, binary.count)] {
                        let prefix = scope.path == "/" ? scope.path : scope.path + "/"
                        predicates.append("(path=? OR (path>=? AND path<?))")
                        arguments += [scope.path, prefix, String(prefix.dropLast()) + "0"]
                    }
                    try collect(" AND (" + predicates.joined(separator: " OR ") + ")", arguments)
                }
                if !skipFallback {
                    #if DEBUG
                    self.reconciliationFallbacks.withLock { $0 += 1 }
                    #endif
                    try functions.withMatcher(matcher, in: db) {
                        if onlyASCII {
                            try collect(" AND path GLOB ? AND trace_reconciliation_matches(path)",
                                [agent.rawValue, rootID, "*[^\u{1}-\u{7f}]*"])
                        } else {
                            try collect(" AND trace_reconciliation_matches(path)", [agent.rawValue, rootID])
                        }
                    }
                }
            } else {
                try collect("", [agent.rawValue, rootID])
            }
            #if DEBUG
            let rowCount = rows.count
            self.reconciliationRows.withLock { $0 += rowCount }
            #endif
            return rows.map {
                var candidate = IndexedSourcePath(id: $0["id"], rootID: $0["root_id"], path: $0["path"])
                candidate.revision = .init(device: $0["dev"], inode: $0["inode"],
                    contentGeneration: $0["content_generation"], scannedBytes: $0["scanned_bytes"])
                return candidate
            }
        }
        // Ordinary insensitive and Unicode requests keep their existing reader
        // path. Only ASCII-sensitive requests need the qualified count cache.
        guard onlyASCII else { return try pool.read { try readRows($0, false) } }
        let key = SourcePathKey(agent: agent.rawValue, rootID: rootID)
        let priorContext = sourcePathCacheContext, priorCount = nonASCIIPathCounts[key]
        #if DEBUG
        let snapshotHook = reconciliationSnapshotHookForTesting
        #endif
        let (result, context, count) = try pool.writeWithoutTransaction { db in
            var output: ([IndexedSourcePath], WriterVersion, Int?)?
            try db.inTransaction(.deferred) {
                // Establish the snapshot before data_version. Other connections
                // may commit meanwhile; this version stays fixed until COMMIT.
                let rootExists = try Int64.fetchOne(db, sql: "SELECT id FROM source_root WHERE id=? AND agent=?", arguments: [rootID, agent.rawValue]) != nil
                let context = try WriterVersion(db)
                guard rootExists else { output = ([], context, nil); return .commit }
                let count: Int
                if context == priorContext, let priorCount { count = priorCount }
                else {
                    count = try Int.fetchOne(db, sql: "SELECT count(*) FROM source_file WHERE agent=? AND root_id=? AND path GLOB ?",
                        arguments: [agent.rawValue, rootID, "*[^\u{1}-\u{7f}]*"]) ?? 0
                    #if DEBUG
                    self.reconciliationClassifications.withLock { $0 += 1 }
                    #endif
                }
                #if DEBUG
                snapshotHook?()
                #endif
                output = (try readRows(db, count == 0), context, count)
                return .commit
            }
            return output!
        }
        if sourcePathCacheContext != context { nonASCIIPathCounts.removeAll() }
        sourcePathCacheContext = context
        if let count { nonASCIIPathCounts[key] = count }
        else { nonASCIIPathCounts.removeValue(forKey: key) }
        return result
    }

    #if DEBUG
    nonisolated func withReconciliationMatcherForTesting(path: String, _ body: @Sendable (Database) throws -> Bool) throws -> Bool {
        let functions = reconciliationFunctions
        let scope = TraceFileIO.CanonicalPath(path: path, comparisonKey: path, isCaseSensitive: true)
        return try pool.read { db in try functions.withMatcher(.init([scope]), in: db) { try body(db) } }
    }
    func reconciliationFunctionReuseForTesting() throws -> (before: Int, after: Int, restored: Bool, reprepares: Int) {
        let functions = reconciliationFunctions
        return try pool.read { db in
            let statement = try db.cachedStatement(sql: "SELECT 42")
            _ = try Int.fetchOne(statement)
            let before = functions.registrations.withLock { $0 }
            for name in ["/first", "/second"] {
                let scope = TraceFileIO.CanonicalPath(path: name, comparisonKey: name, isCaseSensitive: true)
                try functions.withMatcher(.init([scope]), in: db) {
                    guard try Bool.fetchOne(db, sql: "SELECT trace_reconciliation_matches(?)", arguments: [name]) == true else { throw CancellationError() }
                }
            }
            do { try functions.withMatcher(.init([]), in: db) { throw CancellationError() } } catch { }
            let restored: Bool
            do { _ = try Bool.fetchOne(db, sql: "SELECT trace_reconciliation_matches('/first')"); restored = false } catch { restored = true }
            _ = try Int.fetchOne(statement)
            return (before, functions.registrations.withLock { $0 }, restored,
                Int(sqlite3_stmt_status(statement.sqliteStatement, SQLITE_STMTSTATUS_REPREPARE, 0)))
        }
    }
    private var reconciliationSnapshotHookForTesting: (@Sendable () -> Void)?
    func setReconciliationSnapshotHookForTesting(_ hook: (@Sendable () -> Void)?) { reconciliationSnapshotHookForTesting = hook }
    var reconciliationCachedRootsForTesting: Int { nonASCIIPathCounts.count }
    func reconciliationCachedCountForTesting(agent: AgentKind, rootID: Int64) -> Int? {
        nonASCIIPathCounts[.init(agent: agent.rawValue, rootID: rootID)]
    }
    private nonisolated let reconciliationClassifications = OSAllocatedUnfairLock(initialState: 0)
    private nonisolated let reconciliationFallbacks = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var reconciliationClassificationsForTesting: Int { reconciliationClassifications.withLock { $0 } }
    nonisolated var reconciliationFallbacksForTesting: Int { reconciliationFallbacks.withLock { $0 } }
    private nonisolated let reconciliationRows = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var reconciliationRowsForTesting: Int { reconciliationRows.withLock { $0 } }
    nonisolated var reconciliationPredicatesForTesting: Int { reconciliationFunctions.predicates.withLock { $0 } }
    #endif

    private var rollupFailures: Set<IndexFailureDiagnostic> = []
    private static let rollupLog = Logger(subsystem: "me.haroldmartin.Trace", category: "Rollup repair")
    #if DEBUG
    private(set) var rollupFailureDiagnosticsForTesting: [IndexFailureDiagnostic] = []
    var rollupFailureLogCountForTesting: Int { rollupFailureDiagnosticsForTesting.count }
    #endif

    public func rebuildUsageRollups(
        timeZoneID: String = TimeZone.autoupdatingCurrent.identifier
    ) async throws {
        _ = try await repairUsageRollups(timeZoneID: timeZoneID, onlyIfDirty: false)
    }

    private func delayUsageRollupRebuildForTesting() async throws {
        if let delay = TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_ROLLUP_REBUILD_DELAY_MS",
            cappedAt: 30_000,
            marker: .line("started", pathKey: "TRACE_TEST_ROLLUP_REBUILD_STARTED_PATH")
        ) {
            try await TraceTestHooks.waitForRelease(
                pathKey: "TRACE_TEST_ROLLUP_REBUILD_RELEASE_PATH", timeoutMilliseconds: delay
            )
        }
    }

    @discardableResult
    public func rebuildUsageRollupsIfDirty(
        timeZoneID: String = TimeZone.autoupdatingCurrent.identifier
    ) async throws -> Bool {
        try await repairUsageRollups(timeZoneID: timeZoneID, onlyIfDirty: true)
    }

    private func repairUsageRollups(timeZoneID: String, onlyIfDirty: Bool) async throws -> Bool {
        do {
            if onlyIfDirty {
                let dirty = try await pool.read { try Self.usageRollupsAreDirty(in: $0, timeZoneID: timeZoneID) }
                if !dirty { rollupFailures.removeAll(); return false }
            }
            #if DEBUG
            if let error = nextRollupRebuildError {
                nextRollupRebuildError = nil
                throw error
            }
            #endif
            try await delayUsageRollupRebuildForTesting()
            try Task.checkCancellation()
            let rebuilt = try await pool.writeWithoutTransaction { db in
                try Self.rebuildUsageRollups(in: db, timeZoneID: timeZoneID, onlyIfDirty: onlyIfDirty)
            }
            rollupFailures.removeAll()
            if rebuilt { TraceTestHooks.appendLine("rebuilt", pathKey: "TRACE_TEST_ROLLUP_REBUILD_AUDIT_PATH") }
            return rebuilt
        } catch is CancellationError { throw CancellationError() }
        catch {
            let diagnostic = IndexFailureDiagnostic(error)
            if rollupFailures.insert(diagnostic).inserted {
                diagnostic.log(operation: "Usage repair", logger: Self.rollupLog)
                #if DEBUG
                rollupFailureDiagnosticsForTesting.append(diagnostic)
                #endif
            }
            throw error
        }
    }

    private static func usageRollupsAreDirty(
        in db: Database, timeZoneID: String
    ) throws -> Bool {
        let flag = try String.fetchOne(
            db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_dirty'"
        )
        let storedZone = try String.fetchOne(
            db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_timezone'"
        )
        return flag != "0" || storedZone != timeZoneID
    }

    private static func rebuildUsageRollups(
        in db: Database, timeZoneID: String, onlyIfDirty: Bool
    ) throws -> Bool {
        var rebuilt = false
        try db.inTransaction {
            if onlyIfDirty {
                let dirty = try usageRollupsAreDirty(in: db, timeZoneID: timeZoneID)
                if !dirty { return .commit }
            }
            try db.execute(sql: "DELETE FROM usage_daily")
            try db.execute(sql: """
                INSERT INTO usage_daily(
                    day, project_id, model, is_sidechain, input_tokens, output_tokens,
                    cache_write_tokens, cache_read_tokens, reasoning_tokens
                )
                WITH canonical AS (
                    SELECT u.*,
                           row_number() OVER (
                               PARTITION BY u.agent, u.dedupe_key
                               ORDER BY coalesce(u.output_tokens, -1) DESC, u.id DESC
                           ) AS occurrence,
                           max(u.input_tokens) OVER response AS total_input,
                           max(u.output_tokens) OVER response AS total_output,
                           max(u.cache_write_tokens) OVER response AS total_cache_write,
                           max(u.cache_read_tokens) OVER response AS total_cache_read,
                           max(u.reasoning_tokens) OVER response AS total_reasoning
                    FROM usage_observation u
                    WHERE u.agent IN (SELECT agent FROM supported_agent)
                    WINDOW response AS (PARTITION BY u.agent, u.dedupe_key)
                )
                SELECT strftime('%Y-%m-%d', c.ts / 1000, 'unixepoch', 'localtime'),
                       coalesce(c.project_id, s.project_id), c.model, c.is_sidechain,
                       sum(coalesce(c.total_input, 0)),
                       sum(coalesce(c.total_output, 0)),
                       sum(coalesce(c.total_cache_write, 0)),
                       sum(coalesce(c.total_cache_read, 0)),
                       sum(coalesce(c.total_reasoning, 0))
                FROM canonical c
                JOIN session s ON s.id = c.session_id
                WHERE c.occurrence = 1
                GROUP BY 1, 2, 3, 4
                """)
            try db.execute(sql: "UPDATE trace_meta SET value='0' WHERE key='usage_rollups_dirty'")
            try db.execute(
                sql: "INSERT INTO trace_meta(key, value) VALUES ('usage_rollups_timezone', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                arguments: [timeZoneID]
            )
            rebuilt = true
            return .commit
        }
        return rebuilt
    }

    private nonisolated static func recoverEncodedCursorTimestamp(_ rowID: Int64) -> Int64? {
        guard rowID >= 0 else { return nil }
        let timestamp = rowID >> 20
        // Boundary buckets can contain clamped dates. Overflow IDs have no
        // timestamp bits, so only interior positive buckets are recoverable.
        return timestamp > 0 && timestamp < (Int64.max >> 20) ? timestamp : nil
    }

    public func search(
        query: String,
        filters: SearchFilters = .init(),
        sort: SearchSort = .recency,
        cursor: SearchCursor? = nil,
        limit: Int = 200
    ) throws -> SearchPage {
        let performanceInterval = TracePerformance.begin("Database Search")
        defer { TracePerformance.end(performanceInterval) }
        guard let pattern = FTSQueryParser.parse(query) else { return .init(results: [], nextCursor: nil) }
        return try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            var filterArguments = StatementArguments()
            var predicates = ["s.agent IN (SELECT agent FROM supported_agent)"]

            if !filters.agents.isEmpty {
                let values = filters.agents.sorted { $0.rawValue < $1.rawValue }
                predicates.append("s.agent IN (\(Array(repeating: "?", count: values.count).joined(separator: ",")))")
                for value in values { filterArguments += [value.rawValue] }
            }
            if let projectCanonicalKey = filters.projectCanonicalKey {
                predicates.append("p.canonical_key = ?")
                filterArguments += [projectCanonicalKey]
            }
            if let from = filters.fromMilliseconds {
                predicates.append("m.ts >= ?")
                filterArguments += [from]
            }
            if let to = filters.toMilliseconds {
                predicates.append("m.ts <= ?")
                filterArguments += [to]
            }
            if filters.errorsOnly { predicates.append("(m.has_error = 1 OR s.had_error = 1)") }

            let filterSQL = " AND " + predicates.joined(separator: " AND ")
            let sql: String
            var arguments: StatementArguments = [pattern]
            if sort == .recency {
                let maximumTimestamp = Int64.max >> 20
                let hasOverflow = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM message WHERE id<0)") == true
                let hasClampedDates = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM message WHERE ts<0 OR ts>?)",
                                                       arguments: [maximumTimestamp]) == true
                let cursorHasClampedDate = cursor?.timestampMilliseconds.map { $0 < 0 || $0 > maximumTimestamp } ?? false
                let needsTimestampCursor = hasOverflow || hasClampedDates || cursorHasClampedDate || (cursor?.rowID ?? 0) < 0
                let selection = """
                    SELECT m.id, m.session_id, s.project_id,
                           p.canonical_key AS project_canonical_key,
                           p.display_name AS project_name,
                           coalesce(s.generated_title, s.first_user_message, s.title, 'Untitled session') AS session_title,
                           s.agent, s.has_plan,
                           m.source_key, m.external_uuid, s.external_id, m.role, m.ts, m.prefix, sf.path AS source_path,
                           (SELECT path FROM source_root WHERE id=sf.root_id) AS configured_root,
                            NULL AS score
                    FROM message_fts
                    JOIN message m ON m.id = message_fts.rowid
                    JOIN session s ON s.id = m.session_id
                    JOIN project p ON p.id = s.project_id
                    JOIN source_file sf ON sf.id = m.source_file_id
                    WHERE message_fts MATCH ?
                    """
                var timestampCursor = ""
                var timestampArguments = StatementArguments()
                var normalCursor = ""
                var normalArguments = StatementArguments()
                if let cursor {
                    if needsTimestampCursor {
                        let timestamp = try cursor.timestampMilliseconds
                            ?? Int64.fetchOne(db, sql: "SELECT ts FROM message WHERE id=?", arguments: [cursor.rowID])
                            ?? Self.recoverEncodedCursorTimestamp(cursor.rowID)
                        guard let timestamp else { throw SessionSourceError.missingRecord(String(cursor.rowID)) }
                        let identifiers = cursor.rowID < 0 ? "(m.id >= 0 OR m.id < ?)" : "(m.id >= 0 AND m.id < ?)"
                        timestampCursor = " AND (m.ts < ? OR (m.ts = ? AND \(identifiers)))"
                        timestampArguments += [timestamp, timestamp, cursor.rowID]
                        if cursor.rowID >= 0, !hasClampedDates, !cursorHasClampedDate {
                            normalCursor = " AND message_fts.rowid < ?"
                            normalArguments += [cursor.rowID]
                        } else {
                            // Timestamp-encoded normal IDs admit a bounded FTS scan.
                            let upper = timestamp < 0 ? -1 : timestamp >= maximumTimestamp
                                ? Int64.max : (timestamp << 20) | ((1 << 20) - 1)
                            normalCursor = " AND message_fts.rowid <= ?" + timestampCursor
                            normalArguments += [upper]
                            normalArguments += timestampArguments
                        }
                    } else {
                        normalCursor = " AND message_fts.rowid < ?"
                        normalArguments += [cursor.rowID]
                    }
                }
                let lowestNormalID: Int64 = hasClampedDates ? 1 << 20 : 0
                let highestNormalID: Int64 = maximumTimestamp << 20
                var normalRange = " AND message_fts.rowid >= ?"
                var normalRangeArguments: StatementArguments = [lowestNormalID]
                if hasClampedDates {
                    normalRange += " AND message_fts.rowid < ?"
                    normalRangeArguments += [highestNormalID]
                }
                var normal: StatementArguments = [pattern]
                normal += normalRangeArguments; normal += normalArguments
                normal += filterArguments; normal += [limit + 1]
                var candidates = try Row.fetchAll(db, sql: selection + normalRange + normalCursor + filterSQL
                    + " ORDER BY message_fts.rowid DESC LIMIT ?", arguments: normal)
                var exceptionalRanges: [(String, StatementArguments)] = []
                if hasOverflow { exceptionalRanges.append((" AND message_fts.rowid < 0", .init())) }
                if hasClampedDates {
                    exceptionalRanges.append((" AND message_fts.rowid >= 0 AND message_fts.rowid < ?", [lowestNormalID]))
                    exceptionalRanges.append((" AND message_fts.rowid >= ?", [highestNormalID]))
                }
                for (range, rangeArguments) in exceptionalRanges {
                    var values: StatementArguments = [pattern]
                    values += rangeArguments; values += timestampArguments
                    values += filterArguments; values += [limit + 1]
                    candidates += try Row.fetchAll(db, sql: selection + range + timestampCursor + filterSQL
                        + " ORDER BY m.ts DESC, (m.id < 0) DESC, m.id DESC LIMIT ?", arguments: values)
                }
                if !exceptionalRanges.isEmpty {
                    candidates.sort { left, right in
                        let lt: Int64 = left["ts"], rt: Int64 = right["ts"]
                        if lt != rt { return lt > rt }
                        let li: Int64 = left["id"], ri: Int64 = right["id"]
                        if (li < 0) != (ri < 0) { return li < 0 }
                        return li > ri
                    }
                }
                let hasMore = candidates.count > limit
                let results = candidates.prefix(limit).compactMap { searchResult(from: $0, generation: generation) }
                let next = hasMore ? results.last.map {
                    SearchCursor(rowID: $0.id, rank: nil, timestampMilliseconds: $0.timestampMilliseconds)
                } : nil
                return SearchPage(results: results, nextCursor: next, contentGeneration: generation)
            } else {
                var cursorSQL = ""
                if let cursor, let rank = cursor.rank {
                    cursorSQL = " AND (r.score > ? OR (r.score = ? AND r.rowid < ?))"
                    arguments += [rank, rank, cursor.rowID]
                }
                arguments += filterArguments
                arguments += [limit + 1]
                sql = """
                    WITH ranked AS (
                        SELECT rowid, bm25(message_fts) AS score
                        FROM message_fts
                        WHERE message_fts MATCH ?
                    )
                    SELECT m.id, m.session_id, s.project_id,
                           p.canonical_key AS project_canonical_key,
                           p.display_name AS project_name,
                           coalesce(s.generated_title, s.first_user_message, s.title, 'Untitled session') AS session_title,
                           s.agent, s.has_plan,
                           m.source_key, m.external_uuid, s.external_id, m.role, m.ts, m.prefix, sf.path AS source_path,
                           (SELECT path FROM source_root WHERE id=sf.root_id) AS configured_root,
                            r.score
                    FROM ranked r
                    JOIN message m ON m.id = r.rowid
                    JOIN session s ON s.id = m.session_id
                    JOIN project p ON p.id = s.project_id
                    JOIN source_file sf ON sf.id = m.source_file_id
                    WHERE 1=1\(cursorSQL)\(filterSQL)
                    ORDER BY r.score ASC, r.rowid DESC
                    LIMIT ?
                    """
            }

            var rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
            let hasMore = rows.count > limit
            if hasMore { rows.removeLast(rows.count - limit) }
            let results = rows.compactMap { searchResult(from: $0, generation: generation) }
            let next = hasMore ? results.last.map { SearchCursor(rowID: $0.id, rank: $0.rank, timestampMilliseconds: $0.timestampMilliseconds) } : nil
            return SearchPage(results: results, nextCursor: next, contentGeneration: generation)
        }
    }

    func metadataRevision(sourceID: Int64) throws -> String? {
        try pool.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT metadata_revision FROM source_file WHERE id=?",
                arguments: [sourceID]
            )
        }
    }

    /// Seeds a tail-only metadata scan with the session used by the latest
    /// display record before its checkpoint. The fallback covers sources that
    /// have produced usage or events but no displayable message yet.
    func metadataSessionContext(sourceID: Int64, before checkpoint: Int64) throws -> String? {
        try pool.read { db in
            if let externalID = try String.fetchOne(db, sql: """
                SELECT s.external_id
                FROM message m
                JOIN session s ON s.id=m.session_id
                WHERE m.source_file_id=? AND m.loc_kind=? AND m.loc_offset < ?
                ORDER BY m.loc_offset DESC, m.id DESC
                LIMIT 1
                """, arguments: [sourceID, LocatorKind.byteRange.rawValue, checkpoint]) {
                return externalID
            }
            return try String.fetchOne(db, sql: """
                SELECT external_id
                FROM session
                WHERE source_file_id=?
                ORDER BY last_activity_at DESC, id DESC
                LIMIT 1
                """, arguments: [sourceID])
        }
    }

    func updateMetadata(
        sourceID: Int64,
        revision: String,
        scan: SessionMetadataScan,
        mode: MetadataUpdateMode
    ) throws -> Bool {
        try pool.write { db in
            var changed = false
            for (externalID, metadata) in scan.sessions {
                let before = try Row.fetchOne(db, sql: "SELECT first_user_message, generated_title, has_plan FROM session WHERE source_file_id=? AND external_id=?",
                                              arguments: [sourceID, externalID])
                switch mode {
                case .replace:
                    try db.execute(sql: """
                        UPDATE session SET
                            first_user_message=?,
                            generated_title=CASE WHEN agent=? THEN generated_title ELSE ? END,
                            has_plan=?
                        WHERE source_file_id=? AND external_id=?
                        """, arguments: [
                            metadata.firstUserMessage,
                            AgentKind.codex.rawValue,
                            metadata.title,
                            metadata.hasPlan,
                            sourceID,
                            externalID,
                        ])
                case .merge:
                    try db.execute(sql: """
                        UPDATE session SET
                            first_user_message=coalesce(first_user_message, ?),
                            generated_title=CASE WHEN ? THEN ? ELSE coalesce(generated_title, ?) END,
                            has_plan=CASE WHEN has_plan=1 OR ? THEN 1 ELSE 0 END
                        WHERE source_file_id=? AND external_id=?
                        """, arguments: [
                            metadata.firstUserMessage,
                            metadata.titleIsExplicit,
                            metadata.title,
                            metadata.title,
                            metadata.hasPlan,
                            sourceID,
                            externalID,
                        ])
                }
                let after = try Row.fetchOne(db, sql: "SELECT first_user_message, generated_title, has_plan FROM session WHERE source_file_id=? AND external_id=?",
                                             arguments: [sourceID, externalID])
                let oldFirst: String? = before?["first_user_message"]
                let newFirst: String? = after?["first_user_message"]
                let oldTitle: String? = before?["generated_title"]
                let newTitle: String? = after?["generated_title"]
                let oldPlan: Bool? = before?["has_plan"]
                let newPlan: Bool? = after?["has_plan"]
                if oldFirst != newFirst || oldTitle != newTitle || oldPlan != newPlan {
                    changed = true
                }
            }
            try db.execute(sql: "UPDATE source_file SET metadata_revision=?, metadata_session_id=? WHERE id=?",
                           arguments: [revision, scan.finalSessionID, sourceID])
            return changed
        }
    }

    func hasUntitledCodexSessions(sourceID: Int64) throws -> Bool {
        if failNextCodexTitleLookupForTesting {
            failNextCodexTitleLookupForTesting = false
            throw SessionSourceError.unreadableFile("synthetic Codex title lookup failure")
        }
        return try pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM session WHERE source_file_id=? AND agent=? AND generated_title IS NULL)",
                              arguments: [sourceID, AgentKind.codex.rawValue]) ?? false
        }
    }

    struct CodexSessionIdentity: Hashable, Sendable {
        let sourcePath: String
        let externalID: String
    }

    struct CodexNameUpdateResult: Sendable {
        let changed: Bool
        let deferredSessionIDs: Set<CodexSessionIdentity>
        let resolvedSessionIDs: Set<CodexSessionIdentity>
        let existingSessionIDs: Set<CodexSessionIdentity>
        var deferredLegacyCount: Int { deferredSessionIDs.count }
    }

    func updateCodexNames(
        _ names: [String: CodexName], root: URL,
        sourceID: Int64? = nil, policy: CodexNameUpdatePolicy = .complete,
        fillOnlyOrigins: Set<CodexNameOrigin> = [],
        localOriginDirectory: String? = nil
    ) throws -> Bool {
        try updateCodexNamesResult(
            names, root: root, sourceID: sourceID, policy: policy,
            fillOnlyOrigins: fillOnlyOrigins,
            localOriginDirectory: localOriginDirectory
        ).changed
    }

    func updateCodexNamesResult(
        _ names: [String: CodexName], root: URL,
        sourceID: Int64? = nil, policy: CodexNameUpdatePolicy = .complete,
        fillOnlyOrigins: Set<CodexNameOrigin> = [],
        localOriginDirectory: String? = nil
    ) throws -> CodexNameUpdateResult {
        let rows = try pool.read { db in
            let fields = """
                SELECT s.id, sf.path AS source_path, s.external_id, s.generated_title,
                       s.codex_name_origin, s.codex_applied_name FROM session s
                JOIN source_file sf ON sf.id=s.source_file_id
                JOIN source_root sr ON sr.id=sf.root_id
                """
            if let sourceID {
                return try Row.fetchAll(db, sql: fields + " WHERE s.source_file_id=? AND s.agent=? AND sr.path=?",
                                        arguments: [sourceID, AgentKind.codex.rawValue,
                                                    root.standardizedFileURL.path])
            }
            return try Row.fetchAll(db, sql: fields + " WHERE s.agent=? AND sr.path=?",
                                    arguments: [AgentKind.codex.rawValue, root.standardizedFileURL.path])
        }
        var deferredSessionIDs: Set<CodexSessionIdentity> = []
        var resolvedSessionIDs: Set<CodexSessionIdentity> = []
        let existingSessionIDs = Set(rows.map { row in
            CodexSessionIdentity(sourcePath: row["source_path"], externalID: row["external_id"])
        })
        let updates: [(Int64, String?, String?, String?, CodexName?)] = rows.compactMap { row in
            let id: Int64 = row["id"]
            let externalID: String = row["external_id"]
            let identity = CodexSessionIdentity(sourcePath: row["source_path"], externalID: externalID)
            let existing: String? = row["generated_title"]
            let origin: String? = row["codex_name_origin"]
            let parsedOrigin = origin.flatMap(CodexNameOrigin.init(storedValue:))
            let applied: String? = row["codex_applied_name"]
            let candidate = names[externalID]
            switch policy {
            case .fillMissing:
                guard existing == nil, candidate != nil else { return nil }
            case .partial:
                guard let candidate else { return nil }
                if existing != nil {
                    // A migrated title has no trustworthy provider or applied value.
                    // Only a complete provider read may take ownership of it.
                    guard origin != nil, applied != nil else {
                        if existing != candidate.value && !fillOnlyOrigins.contains(candidate.origin) {
                            deferredSessionIDs.insert(identity)
                        } else if existing == candidate.value && !fillOnlyOrigins.contains(candidate.origin) {
                            resolvedSessionIDs.insert(identity)
                        }
                        return nil
                    }
                    let trustedHigherPriorityName = candidate.origin.provider == .stateName
                    let trustedLocalOverride = localOriginDirectory.map { directory in
                        candidate.origin.directoryPath == directory
                            && parsedOrigin?.directoryPath != directory
                    } ?? false
                    let recoveredIndexTitle = candidate.origin.provider == .sessionIndex
                        && parsedOrigin?.provider == .stateTitle
                        && parsedOrigin?.directoryPath == candidate.origin.directoryPath
                    guard !fillOnlyOrigins.contains(candidate.origin),
                          (parsedOrigin == candidate.origin
                           || trustedHigherPriorityName || trustedLocalOverride
                           || recoveredIndexTitle),
                          applied == existing else { return nil }
                }
            case .complete:
                break
            }
            if candidate != nil { resolvedSessionIDs.insert(identity) }
            guard existing != candidate?.value || origin != candidate?.origin.storedValue
                || applied != candidate?.value else { return nil }
            return (id, existing, origin, applied, candidate)
        }
        guard !updates.isEmpty else {
            return .init(changed: false, deferredSessionIDs: deferredSessionIDs,
                         resolvedSessionIDs: resolvedSessionIDs, existingSessionIDs: existingSessionIDs)
        }
        codexNameWriteTransactionCount += 1
        let changed = try pool.write { db in
            var changed = false
            for (id, existing, origin, applied, candidate) in updates {
                try db.execute(
                    sql: """
                        UPDATE session SET generated_title=?, codex_name_origin=?, codex_applied_name=?
                        WHERE id=? AND generated_title IS ? AND codex_name_origin IS ?
                            AND codex_applied_name IS ?
                        """,
                    arguments: [candidate?.value, candidate?.origin.storedValue, candidate?.value,
                                id, existing, origin, applied]
                )
                changed = changed || db.changesCount > 0
            }
            return changed
        }
        return .init(changed: changed, deferredSessionIDs: deferredSessionIDs,
                         resolvedSessionIDs: resolvedSessionIDs, existingSessionIDs: existingSessionIDs)
    }

    public func projects() throws -> [ProjectSummary] {
        try pool.read { try projects(in: $0) }
    }

    private nonisolated func projects(in db: Database) throws -> [ProjectSummary] {
        try Row.fetchAll(db, sql: """
            SELECT p.id, p.canonical_key, p.display_name, p.root_path,
                   count(s.id) AS session_count,
                   coalesce(max(s.last_activity_at), 0) AS last_activity
            FROM project p JOIN session s ON s.project_id=p.id
                AND s.agent IN (SELECT agent FROM supported_agent)
            GROUP BY p.id ORDER BY last_activity DESC
            """).map {
                .init(
                    id: $0["id"], canonicalKey: $0["canonical_key"],
                    displayName: $0["display_name"], rootPath: $0["root_path"],
                    sessionCount: $0["session_count"], lastActivityMilliseconds: $0["last_activity"]
                )
            }
    }

    public func sessions(
        projectCanonicalKey: String? = nil, limit: Int = 500
    ) throws -> [SessionSummary] {
        try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            var predicates = ["s.agent IN (SELECT agent FROM supported_agent)"]
            var arguments = StatementArguments()
            if let projectCanonicalKey {
                predicates.append("p.canonical_key=?")
                arguments += [projectCanonicalKey]
            }
            arguments += [limit]
            return try Row.fetchAll(db, sql: """
                SELECT s.*, coalesce(s.generated_title, s.first_user_message, s.title, 'Untitled session') AS resolved_title,
                       sf.path AS source_path,
                           (SELECT path FROM source_root WHERE id=sf.root_id) AS configured_root,

                       sf.content_generation AS source_generation,
                       p.canonical_key AS project_canonical_key
                FROM session s
                JOIN source_file sf ON sf.id=s.source_file_id
                JOIN project p ON p.id=s.project_id
                WHERE \(predicates.joined(separator: " AND "))
                ORDER BY s.last_activity_at DESC, s.id DESC LIMIT ?
                """, arguments: arguments).compactMap { sessionSummary(from: $0, generation: generation) }
        }
    }

    public nonisolated static let sessionPageSize = 200

    public func sessionsPage(projectCanonicalKey: String? = nil, cursor: SessionCursor? = nil,
                             limit: Int = IndexDatabase.sessionPageSize) throws -> SessionPage {
        #if DEBUG
        if failsNextSessionPageRead {
            failsNextSessionPageRead = false
            if let error = nextSessionPageReadError {
                nextSessionPageReadError = nil
                throw error
            }
            throw SessionSourceError.unreadableFile("Synthetic session-page read failure")
        }
        #endif
        guard cursor == nil || cursor?.projectCanonicalKey == projectCanonicalKey else {
            throw IndexDatabaseError.invalidSessionCursor
        }
        let pageSize = max(1, min(limit, 1_000))
        return try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            let total = try sessionCount(projectCanonicalKey: projectCanonicalKey, in: db)
            let rows = try sessionRows(projectCanonicalKey: projectCanonicalKey, cursor: cursor,
                                       limit: pageSize + 1, generation: generation, in: db)
            let sessions = Array(rows.prefix(pageSize))
            return .init(sessions: sessions, totalCount: total,
                         nextCursor: sessionCursor(after: sessions, hasMore: rows.count > pageSize,
                                                   projectCanonicalKey: projectCanonicalKey), contentGeneration: generation)
        }
    }

    /// Refresh all loaded pages in one read transaction. The cursor and optional
    /// revealed session come from that same snapshot.
    public func sessionListSnapshot(projectCanonicalKey: String?, pageCount: Int = 1,
                                    ensuringSessionID: Int64? = nil) async throws -> SessionListSnapshot {
        try await waitForSessionListReadForTesting()
        return try await pool.read { db in
            let generation = try Self.readContentGeneration(db)
            return try sessionListSnapshot(projectCanonicalKey: projectCanonicalKey, pageCount: pageCount,
                                    ensuringSessionID: ensuringSessionID,
                                    total: sessionCount(projectCanonicalKey: projectCanonicalKey, in: db), generation: generation, in: db)
        }
    }

    /// Reuse project counts when refreshing the sidebar instead of counting all
    /// sessions again for every loaded page.
    public func sidebarSnapshot(projectCanonicalKey: String?, pageCount: Int = 1,
                                ensuringSessionID: Int64? = nil) async throws -> SidebarSnapshot {
        try await waitForSessionListReadForTesting()
        let snapshot: SidebarSnapshot = try await pool.read { db in
            let generation = try Self.readContentGeneration(db)
            let projects = try projects(in: db)
            let total = projectCanonicalKey.map { key in
                projects.first { $0.canonicalKey == key }?.sessionCount ?? 0
            } ?? projects.reduce(0) { $0 + $1.sessionCount }
            return .init(projects: projects,
                         recentSessions: try sessionRows(projectCanonicalKey: nil, cursor: nil, limit: 10, generation: generation, in: db),
                         sessionList: try sessionListSnapshot(projectCanonicalKey: projectCanonicalKey,
                            pageCount: pageCount, ensuringSessionID: ensuringSessionID, total: total, generation: generation, in: db),
                         contentGeneration: generation)
        }
        #if DEBUG
        if let gate = sidebarSnapshotPublicationGate {
            sidebarSnapshotWaitingForTesting = true
            await gate.value
            sidebarSnapshotWaitingForTesting = false
        }
        #endif
        try Task.checkCancellation()
        return snapshot
    }

    private nonisolated func sessionCount(projectCanonicalKey: String?, in db: Database) throws -> Int {
        var predicate = "agent IN (SELECT agent FROM supported_agent)"
        var arguments = StatementArguments()
        if let projectCanonicalKey {
            predicate += " AND project_id=(SELECT id FROM project WHERE canonical_key=?)"
            arguments += [projectCanonicalKey]
        }
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM session WHERE \(predicate)",
                                arguments: arguments) ?? 0
    }

    private nonisolated func sessionRows(projectCanonicalKey: String?, cursor: SessionCursor?, limit: Int,
                             generation: IndexContentGeneration, in db: Database) throws -> [SessionSummary] {
        var predicates = ["s.agent IN (SELECT agent FROM supported_agent)"]
        var arguments = StatementArguments()
        if let projectCanonicalKey {
            predicates.append("p.canonical_key=?")
            arguments += [projectCanonicalKey]
        }
        if let cursor {
            predicates.append("(s.last_activity_at < ? OR (s.last_activity_at = ? AND s.id < ?))")
            arguments += [cursor.lastActivityMilliseconds, cursor.lastActivityMilliseconds, cursor.sessionID]
        }
        arguments += [limit]
        return try Row.fetchAll(db, sql: """
            SELECT s.*, coalesce(s.generated_title, s.first_user_message, s.title, 'Untitled session') AS resolved_title,
                   sf.path AS source_path,
                           (SELECT path FROM source_root WHERE id=sf.root_id) AS configured_root,
                            sf.content_generation AS source_generation,
                   p.canonical_key AS project_canonical_key
            FROM session s JOIN source_file sf ON sf.id=s.source_file_id JOIN project p ON p.id=s.project_id
            WHERE \(predicates.joined(separator: " AND "))
            ORDER BY s.last_activity_at DESC, s.id DESC LIMIT ?
            """, arguments: arguments).compactMap { sessionSummary(from: $0, generation: generation) }
    }

    private nonisolated func sessionCursor(after sessions: [SessionSummary], hasMore: Bool,
                               projectCanonicalKey: String?) -> SessionCursor? {
        guard hasMore, let last = sessions.last else { return nil }
        return .init(projectCanonicalKey: projectCanonicalKey,
                     lastActivityMilliseconds: last.lastActivityMilliseconds, sessionID: last.id)
    }

    private nonisolated func sessionListSnapshot(projectCanonicalKey: String?, pageCount: Int,
                                     ensuringSessionID: Int64?, total: Int,
                                     generation: IndexContentGeneration, in db: Database) throws -> SessionListSnapshot {
        let pageSize = Self.sessionPageSize
        let pages = max(1, min(pageCount, max(1, (total + pageSize - 1) / pageSize)))
        let limit = pages * pageSize
        let rows = try sessionRows(projectCanonicalKey: projectCanonicalKey, cursor: nil, limit: limit + 1, generation: generation, in: db)
        var sessions = Array(rows.prefix(limit))
        let cursor = sessionCursor(after: sessions, hasMore: rows.count > limit, projectCanonicalKey: projectCanonicalKey)
        if let ensuringSessionID, !sessions.contains(where: { $0.id == ensuringSessionID }),
           let ensured = try transcriptSession(id: ensuringSessionID, generation: generation, in: db),
           (projectCanonicalKey == nil || ensured.projectCanonicalKey == projectCanonicalKey) {
            sessions.append(ensured)
            sessions.sort { ($0.lastActivityMilliseconds, $0.id) > ($1.lastActivityMilliseconds, $1.id) }
        }
        return .init(sessions: sessions, totalCount: total, nextCursor: cursor, pageCount: pages, contentGeneration: generation)
    }

    #if DEBUG
    private var checkpointReadErrors: [String: Error] = [:]
    private var checkpointReadAttempts: [String: Int] = [:]
    func failCheckpointReadOnceForTesting(_ error: Error, stream: String) { checkpointReadErrors[stream] = error }
    func checkpointReadCountForTesting(stream: String) -> Int { checkpointReadAttempts[stream, default: 0] }
    private var navigationCaptureReads = 0
    private var navigationResolutionReads = 0
    func navigationReadCountsForTesting() -> (capture: Int, resolution: Int) { (navigationCaptureReads, navigationResolutionReads) }
    private var sessionListReadGate: Task<Void, Never>?
    private var sessionListReadCount = 0
    private var failsNextSessionListRead = false
    private var nextSessionListReadError: DatabaseError?
    private var failsNextSessionPageRead = false
    private var nextSessionPageReadError: DatabaseError?
    private var nextUsageReadError: DatabaseError?
    private var nextScopeReadError: Error?
    func failScopeReadOnceForTesting(_ error: Error) { nextScopeReadError = error }
    private var usageReadAttempts = 0
    private var nextSessionReadError: DatabaseError?
    private var nextFailureCountsError: DatabaseError?
    private var sessionReadAttempts = 0
    private var sourceHealthReadAttempts = 0
    private var statisticsReadAttempts = 0
    private var nextSourceHealthReadError: DatabaseError?
    private var nextStatisticsReadError: DatabaseError?
    private var failingTranscriptReads = 0
    private var sidebarSnapshotPublicationGate: Task<Void, Never>?
    private(set) var sidebarSnapshotWaitingForTesting = false
    func gateSidebarSnapshotPublicationForTesting(_ gate: Task<Void, Never>?) {
        sidebarSnapshotPublicationGate = gate
    }
    func gateSessionListReadsForTesting(_ gate: Task<Void, Never>?) { sessionListReadGate = gate }
    func sessionListReadCountForTesting() -> Int { sessionListReadCount }
    func failSessionListReadOnceForTesting(_ error: DatabaseError? = nil) {
        failsNextSessionListRead = true
        nextSessionListReadError = error
    }
    func failSessionPageReadOnceForTesting(_ error: DatabaseError? = nil) {
        failsNextSessionPageRead = true
        nextSessionPageReadError = error
    }
    func failUsageReadOnceForTesting(_ error: DatabaseError) { nextUsageReadError = error }
    private var nextRollupRebuildError: DatabaseError?
    func failRollupRebuildOnceForTesting(_ error: DatabaseError) { nextRollupRebuildError = error }
    func usageReadCountForTesting() -> Int { usageReadAttempts }
    func failFailureCountsOnceForTesting(_ error: DatabaseError) { nextFailureCountsError = error }
    private var navigationCaptureErrorForTesting: DatabaseError?
    private var navigationResolutionErrorForTesting: Error?
    func failNavigationCaptureOnceForTesting(_ error: DatabaseError) { navigationCaptureErrorForTesting = error }
    func failNavigationResolutionOnceForTesting(_ error: DatabaseError) { navigationResolutionErrorForTesting = error }
    public func failTargetResolutionForUITesting() {
        guard TraceTestHooks.isUITesting else { return }
        navigationResolutionErrorForTesting = DatabaseError(resultCode: .SQLITE_BUSY)
    }
    func cancelNavigationResolutionOnceForTesting() { navigationResolutionErrorForTesting = CancellationError() }
    func failSessionReadOnceForTesting(_ error: DatabaseError) { nextSessionReadError = error }
    func sessionReadCountForTesting() -> Int { sessionReadAttempts }
    func sessionReadFailurePendingForTesting() -> Bool { nextSessionReadError != nil }
    func failSourceHealthReadOnceForTesting(_ error: DatabaseError) { nextSourceHealthReadError = error }
    func failStatisticsReadOnceForTesting(_ error: DatabaseError) { nextStatisticsReadError = error }
    func summaryMetadataReadCountsForTesting() -> (health: Int, statistics: Int) {
        (sourceHealthReadAttempts, statisticsReadAttempts)
    }
    func failTranscriptReadOnceForTesting() { failingTranscriptReads = 1 }
    func failTranscriptReadsForTesting(count: Int) { failingTranscriptReads = max(0, count) }
    func transcriptReadCountForTesting() -> UInt64 { transcriptReadRevision }
    #endif

    private func waitForSessionListReadForTesting() async throws {
        #if DEBUG
        sessionListReadCount += 1
        if let gate = sessionListReadGate { await gate.value }
        if failsNextSessionListRead {
            failsNextSessionListRead = false
            if let error = nextSessionListReadError {
                nextSessionListReadError = nil
                throw error
            }
            throw SessionSourceError.unreadableFile("Synthetic session-list read failure")
        }
        #endif
        try Task.checkCancellation()
    }

    /// Capture before reset delivery: numeric session and message IDs alone are
    /// not durable across clearIndex. The read is one consistent transaction.
    public func captureNavigationReference(sessionID: Int64, anchorMessageID: Int64? = nil) throws -> SessionNavigationReference? {
        #if DEBUG
        if let error = navigationCaptureErrorForTesting { navigationCaptureErrorForTesting = nil; throw error }
        #endif
        #if DEBUG
        navigationCaptureReads += 1
        #endif
        return try pool.read { try captureNavigationReference(sessionID: sessionID, anchorMessageID: anchorMessageID, in: $0) }
    }

    public func captureNavigationReferences(_ anchors: [Int64: Int64?],
            expectedGeneration: IndexContentGeneration? = nil) throws -> [Int64: SessionNavigationReference] {
        try captureNavigationReferences(anchors, expectedGeneration: expectedGeneration, expectedReferences: [:])
    }

    public func captureNavigationReferences(_ anchors: [Int64: Int64?],
            expectedGeneration: IndexContentGeneration?,
            expectedReferences: [Int64: SessionNavigationReference]) throws -> [Int64: SessionNavigationReference] {
        let requests = anchors.map { NavigationCaptureRequest(sessionID: $0.key, anchorMessageID: $0.value,
            expectedReference: expectedReferences[$0.key], anchorGeneration: expectedGeneration ?? contentGeneration) }
        let captured = try captureNavigationReferences(requests, expectedGeneration: expectedGeneration)
        return Dictionary(requests.indices.compactMap { index in captured[index].map { (requests[index].sessionID, $0) } },
            uniquingKeysWith: { _, last in last })
    }

    /// Every result corresponds to its input position; duplicate session IDs do
    /// not collapse independent anchors. The entire capture uses one SQL read.
    public func captureNavigationReferences(_ requests: [NavigationCaptureRequest],
            expectedGeneration: IndexContentGeneration? = nil) throws -> [SessionNavigationReference?] {
        #if DEBUG
        if let error = navigationCaptureErrorForTesting { navigationCaptureErrorForTesting = nil; throw error }
        navigationCaptureReads += 1
        #endif
        return try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            if let expectedGeneration, generation != expectedGeneration { throw CancellationError() }
            return try requests.map { request in
                let numericIsCurrent = request.anchorGeneration == generation
                let stable = request.stableAnchor.flatMap { $0.anchorExternalID != nil || $0.anchorSourceKey != nil ? $0 : nil }
                guard let current = try captureNavigationReference(sessionID: request.sessionID,
                    anchorMessageID: stable == nil && numericIsCurrent ? request.anchorMessageID : nil, in: db) else { return nil }
                if let expected = request.expectedReference,
                   try !matchesReference(expected, current: current, sessionID: request.sessionID,
                        generation: generation, in: db) { return nil }
                if let stable {
                    guard try matchesReference(stable, current: current, sessionID: request.sessionID,
                        generation: generation, in: db) else { return nil }
                    return current.unanchored.preservingAnchor(from: stable)
                }
                return current
            }
        }
    }

    private nonisolated func captureNavigationReference(sessionID: Int64, anchorMessageID: Int64?, in db: Database) throws -> SessionNavigationReference? {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.agent, s.external_id, sf.path, r.path AS root
                FROM session s JOIN source_file sf ON sf.id=s.source_file_id
                JOIN source_root r ON r.id=sf.root_id WHERE s.id=?
                """, arguments: [sessionID]) else { return nil }
            let anchor = try anchorMessageID.flatMap { id in
                try Row.fetchOne(db, sql: "SELECT source_key, external_uuid FROM message WHERE id=? AND session_id=?",
                                 arguments: [id, sessionID])
            }
            let agent: String = row["agent"]
            let root: String = row["root"]
            let path: String = row["path"]
            let session: String = row["external_id"]
            let key: String? = anchor?["source_key"]
            let external: String? = anchor?["external_uuid"]
            return SessionNavigationReference(agent: agent, root: root, path: path,
                externalSessionID: session, anchorSourceKey: key, anchorExternalID: external)
    }

    /// Resolve source identity, never an old row ID. Absence is provisional
    /// until the caller has observed a successful source reconciliation.
    public func resolveNavigationReference(_ reference: SessionNavigationReference, fallbackMessageIndex: Int? = nil) throws
        -> (session: SessionSummary, anchorMessageID: Int64?, anchorMessageIndex: Int?)? {
        #if DEBUG
        if let error = navigationResolutionErrorForTesting { navigationResolutionErrorForTesting = nil; throw error }
        #endif
        #if DEBUG
        navigationResolutionReads += 1
        #endif
        return try pool.read { db in
            try resolveNavigationReference(reference, fallbackMessageIndex: fallbackMessageIndex,
                generation: Self.readContentGeneration(db), in: db)
        }
    }

    public func resolveNavigationReferences(_ references: [SessionNavigationReference: Int?]) throws
        -> [SessionNavigationReference: (session: SessionSummary, anchorMessageID: Int64?, anchorMessageIndex: Int?)] {
        #if DEBUG
        if let error = navigationResolutionErrorForTesting { navigationResolutionErrorForTesting = nil; throw error }
        #endif
        #if DEBUG
        navigationResolutionReads += 1
        #endif
        return try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            return try references.reduce(into: [:]) { result, entry in
                result[entry.key] = try resolveNavigationReference(entry.key, fallbackMessageIndex: entry.value, generation: generation, in: db)
            }
        }
    }

    private nonisolated func resolveNavigationReference(_ reference: SessionNavigationReference, fallbackMessageIndex: Int?,
        generation: IndexContentGeneration, in db: Database) throws
        -> (session: SessionSummary, anchorMessageID: Int64?, anchorMessageIndex: Int?)? {
            let move = try relocation(for: reference, generation: generation, in: db)
            let locator = move?.target ?? reference
            guard let id = try Int64.fetchOne(db, sql: """
                SELECT s.id FROM session s JOIN source_file sf ON sf.id=s.source_file_id
                JOIN source_root r ON r.id=sf.root_id
                WHERE s.agent=? AND r.path=? AND sf.path=? AND s.external_id=?
                """, arguments: [locator.agent, locator.root, locator.path, locator.externalSessionID]),
                  let session = try transcriptSession(id: id, generation: generation, in: db) else { return nil }
            if let move, try Int64.fetchOne(db, sql: "SELECT source_file_id FROM session WHERE id=?", arguments: [id]) != move.sourceID { return nil }
            var anchor: Int64?
            if let external = reference.anchorExternalID {
                anchor = try Int64.fetchOne(db, sql: "SELECT id FROM message WHERE session_id=? AND external_uuid=? ORDER BY seq LIMIT 1",
                                           arguments: [id, external])
            } else if let key = reference.anchorSourceKey {
                anchor = try Int64.fetchOne(db, sql: "SELECT id FROM message WHERE session_id=? AND source_key=?",
                                           arguments: [id, key])
            } else { anchor = nil }
            var index: Int?
            if let anchor {
                index = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM message WHERE session_id=? AND seq <
                                (SELECT seq FROM message WHERE id=? AND session_id=?)
                    """, arguments: [id, anchor, id])
            } else if let fallbackMessageIndex, session.messageCount > 0 {
                let fallback = max(0, min(fallbackMessageIndex, session.messageCount - 1))
                anchor = try Int64.fetchOne(db, sql: "SELECT id FROM message WHERE session_id=? ORDER BY seq LIMIT 1 OFFSET ?",
                                           arguments: [id, fallback])
                if anchor != nil { index = fallback }
            }
            return (session, anchor, index)
    }

    public func session(id: Int64) throws -> SessionSummary? {
        #if DEBUG
        sessionReadAttempts += 1
        if let error = nextSessionReadError {
            nextSessionReadError = nil
            throw error
        }
        #endif
        return try pool.read { db in try transcriptSession(id: id, in: db) }
    }

    public func session(id: Int64, expectedGeneration: IndexContentGeneration) throws -> SessionSummary? {
        try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            guard generation == expectedGeneration else { throw CancellationError() }
            return try transcriptSession(id: id, generation: generation, in: db)
        }
    }

    public func messages(sessionID: Int64) throws -> [MessageSummary] {
        try pool.read { db in try transcriptMessages(sessionID: sessionID, in: db) }
    }

    public func transcriptSnapshot(
        sessionID: Int64, knownSession: SessionSummary? = nil, knownMessageCount: Int? = nil
    ) throws -> SessionTranscriptSnapshot {
        try transcriptSnapshot(sessionID: sessionID, expectedGeneration: nil,
            knownSession: knownSession, knownMessageCount: knownMessageCount)
    }

    public func transcriptSnapshot(sessionID: Int64, expectedGeneration: IndexContentGeneration?,
        knownSession: SessionSummary? = nil, knownMessageCount: Int? = nil) throws -> SessionTranscriptSnapshot {
        try transcriptSnapshot(sessionID: sessionID, expectedGeneration: expectedGeneration,
            expectedReference: nil, knownSession: knownSession, knownMessageCount: knownMessageCount)
    }

    public func transcriptSnapshot(sessionID: Int64, expectedGeneration: IndexContentGeneration?,
        expectedReference: SessionNavigationReference?, knownSession: SessionSummary? = nil,
        knownMessageCount: Int? = nil) throws -> SessionTranscriptSnapshot {
        // This actor does not suspend between assigning the revision and reading
        // the transaction, so revisions order snapshots rather than UI requests.
        transcriptReadRevision += 1
        let readRevision = transcriptReadRevision
        #if DEBUG
        if TraceTestHooks.isUITesting,
           let path = TraceTestHooks.environment["TRACE_TEST_TRANSCRIPT_READ_FAILURE_PATH"],
           FileManager.default.fileExists(atPath: path) {
            throw SessionSourceError.unreadableFile("Synthetic transcript read failure")
        }
        if failingTranscriptReads > 0 {
            failingTranscriptReads -= 1
            throw SessionSourceError.unreadableFile("Synthetic transcript read failure")
        }
        #endif
        return try pool.read { db in
            let generation = try Self.readContentGeneration(db)
            if let expectedGeneration, generation != expectedGeneration { throw CancellationError() }
            var session = try transcriptSession(id: sessionID, generation: generation, in: db)
            if let expectedReference, try !matchesReference(expectedReference, current: session?.navigationReference, sessionID: sessionID, generation: generation, in: db) { session = nil }
            guard let session else { return .init(readRevision: readRevision, session: nil, messages: [], contentGeneration: generation) }
            let unchanged = knownSession?.transcriptIdentity == session.transcriptIdentity
                && knownMessageCount == session.messageCount
            return .init(readRevision: readRevision, session: session, messages: unchanged ? nil
                : try transcriptMessages(sessionID: sessionID, in: db), contentGeneration: generation)
        }
    }

    private nonisolated func transcriptSession(id: Int64, generation: IndexContentGeneration? = nil, in db: Database) throws -> SessionSummary? {
        let generation = try generation ?? Self.readContentGeneration(db)
        return try Row.fetchOne(db, sql: """
            SELECT s.*, coalesce(s.generated_title, s.first_user_message, s.title, 'Untitled session') AS resolved_title,
                   sf.path AS source_path,
                           (SELECT path FROM source_root WHERE id=sf.root_id) AS configured_root,

                   sf.content_generation AS source_generation,
                   p.canonical_key AS project_canonical_key
            FROM session s
            JOIN source_file sf ON sf.id=s.source_file_id
            JOIN project p ON p.id=s.project_id
            WHERE s.id=? AND s.agent IN (SELECT agent FROM supported_agent)
            """, arguments: [id]).flatMap { sessionSummary(from: $0, generation: generation) }
    }

    private func transcriptMessages(sessionID: Int64, in db: Database) throws -> [MessageSummary] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.*, sf.path AS source_path, sf.format AS source_format
            FROM message m
            JOIN source_file sf ON sf.id=m.source_file_id
            JOIN session s ON s.id=m.session_id
            WHERE m.session_id=?
                AND s.agent IN (SELECT agent FROM supported_agent)
            ORDER BY m.seq
            """, arguments: [sessionID])
        return rows.compactMap(messageSummary(from:))
    }

    public func message(id: Int64) throws -> MessageSummary? {
        try message(id: id, expectedGeneration: nil)
    }

    public func message(id: Int64, expectedGeneration: IndexContentGeneration?) throws -> MessageSummary? {
        try pool.read { db in
            if let expectedGeneration, try Self.readContentGeneration(db) != expectedGeneration { throw CancellationError() }
            guard let row = try Row.fetchOne(db, sql: """
                SELECT m.*, sf.path AS source_path, sf.format AS source_format
                FROM message m
                JOIN source_file sf ON sf.id=m.source_file_id
                JOIN session s ON s.id=m.session_id
                WHERE m.id=? AND s.agent IN (SELECT agent FROM supported_agent)
                """, arguments: [id])
            else { return nil }
            return messageSummary(from: row)
        }
    }

    public func sourceHealth() throws -> [SourceHealth] {
        #if DEBUG
        sourceHealthReadAttempts += 1
        if let error = nextSourceHealthReadError {
            nextSourceHealthReadError = nil
            throw error
        }
        #endif
        return try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                WITH scan_health AS (
                    SELECT root_id, max(error) AS error
                    FROM source_scan_error GROUP BY root_id
                ), file_health AS (
                    SELECT f.root_id, count(*) AS file_count, max(h.last_error) AS error
                    FROM source_file f
                    LEFT JOIN adapter_health h ON h.source_file_id=f.id
                    WHERE f.agent IN (SELECT agent FROM supported_agent)
                    GROUP BY f.root_id
                ), session_health AS (
                    SELECT f.root_id, min(s.started_at) AS earliest
                    FROM source_file f
                    JOIN session s ON s.source_file_id=f.id
                    WHERE s.agent IN (SELECT agent FROM supported_agent)
                    GROUP BY f.root_id
                )
                SELECT r.id, r.agent, r.path, r.last_scan_ms,
                       coalesce(e.error, f.error) AS resolved_error,
                       coalesce(f.file_count, 0) AS file_count, s.earliest AS earliest
                FROM source_root r
                LEFT JOIN scan_health e ON e.root_id=r.id
                LEFT JOIN file_health f ON f.root_id=r.id
                LEFT JOIN session_health s ON s.root_id=r.id
                WHERE r.agent IN (SELECT agent FROM supported_agent)
                ORDER BY r.agent, r.path
                """)
            return rows.compactMap(sourceHealth(from:))
        }
    }

    public func usage(fromDay: String?, throughDay: String?, includeSidechains: Bool) throws -> [UsageRollup] {
        #if DEBUG
        usageReadAttempts += 1
        if let error = nextUsageReadError {
            nextUsageReadError = nil
            throw error
        }
        #endif
        return try pool.read { db in
            var predicates: [String] = []
            var arguments = StatementArguments()
            if let fromDay { predicates.append("u.day >= ?"); arguments += [fromDay] }
            if let throughDay { predicates.append("u.day <= ?"); arguments += [throughDay] }
            if !includeSidechains { predicates.append("u.is_sidechain = 0") }
            let whereSQL = predicates.isEmpty ? "" : "WHERE " + predicates.joined(separator: " AND ")
            return try Row.fetchAll(db, sql: """
                SELECT u.*, p.display_name AS project_name
                FROM usage_daily u JOIN project p ON p.id=u.project_id
                \(whereSQL) ORDER BY u.day DESC, p.display_name, u.model
                """, arguments: arguments).map {
                    .init(
                        day: $0["day"], projectID: $0["project_id"], projectName: $0["project_name"],
                        model: $0["model"], isSidechain: $0["is_sidechain"],
                        inputTokens: $0["input_tokens"], outputTokens: $0["output_tokens"],
                        cacheWriteTokens: $0["cache_write_tokens"], cacheReadTokens: $0["cache_read_tokens"],
                        reasoningTokens: $0["reasoning_tokens"]
                    )
                }
        }
    }
}

private func searchResult(from row: Row, generation: IndexContentGeneration) -> SearchResult? {
    let agentRaw: String = row["agent"]
    let roleRaw: String = row["role"]
    guard let agent = AgentKind(rawValue: agentRaw),
          let role = MessageRole(rawValue: roleRaw)
    else { return nil }
    let id: Int64 = row["id"]
    let sessionID: Int64 = row["session_id"]
    let projectID: Int64 = row["project_id"]
    let projectCanonicalKey: String = row["project_canonical_key"]
    let projectName: String = row["project_name"]
    let sessionTitle: String = row["session_title"]
    let timestamp: Int64 = row["ts"]
    let prefix: String = row["prefix"]
    let sourcePath: String = row["source_path"]
    let rank: Double? = row["score"]
    return SearchResult(
        id: id, sessionID: sessionID, projectID: projectID,
        projectCanonicalKey: projectCanonicalKey,
        projectName: projectName, sessionTitle: sessionTitle, sessionHasPlan: row["has_plan"], agent: agent,
        role: role, timestampMilliseconds: timestamp, prefix: prefix,
        sourcePath: sourcePath, rank: rank,
        contentGeneration: generation,
        navigationReference: .init(agent: agentRaw, root: row["configured_root"], path: sourcePath,
            externalSessionID: row["external_id"], anchorSourceKey: row["source_key"], anchorExternalID: row["external_uuid"])
    )
}

private func sessionSummary(from row: Row, generation: IndexContentGeneration) -> SessionSummary? {
    let agentRaw: String = row["agent"]
    guard let agent = AgentKind(rawValue: agentRaw) else { return nil }
    let id: Int64 = row["id"]
    let projectID: Int64 = row["project_id"]
    let projectCanonicalKey: String = row["project_canonical_key"]
    let title: String = row["resolved_title"]
    let startedAt: Int64 = row["started_at"]
    let lastActivity: Int64 = row["last_activity_at"]
    let messageCount: Int = row["message_count"]
    let hadError: Bool = row["had_error"]
    let sourcePath: String = row["source_path"]
    return SessionSummary(
        id: id, projectID: projectID, projectCanonicalKey: projectCanonicalKey, agent: agent,
        title: title, hasPlan: row["has_plan"], startedAtMilliseconds: startedAt,
        lastActivityMilliseconds: lastActivity, messageCount: messageCount,
        hadError: hadError, sourcePath: sourcePath,
        sourceGeneration: row["source_generation"], errorRevision: row["error_revision"],
        contentGeneration: generation,
        navigationReference: .init(agent: agentRaw, root: row["configured_root"], path: sourcePath,
            externalSessionID: row["external_id"], anchorSourceKey: nil, anchorExternalID: nil)
    )
}

private func messageSummary(from row: Row) -> MessageSummary? {
    let roleRaw: String = row["role"]
    let formatRaw: String = row["source_format"]
    guard let role = MessageRole(rawValue: roleRaw),
          let format = SourceFormat(rawValue: formatRaw)
    else { return nil }
    let locatorKindRaw: String = row["loc_kind"]
    let locator = RecordLocator(
        kind: LocatorKind(rawValue: locatorKindRaw) ?? .byteRange,
        offset: row["loc_offset"] as Int64?,
        length: row["loc_length"] as Int64?,
        key: row["loc_key"] as String?
    )
    let id: Int64 = row["id"]
    let timestamp: Int64 = row["ts"]
    let prefix: String = row["prefix"]
    let toolSummary: String? = row["tool_summary"]
    let characterCount: Int = row["char_count"]
    let hasError: Bool = row["has_error"]
    let sourcePath: String = row["source_path"]
    return MessageSummary(
        id: id, role: role, timestampMilliseconds: timestamp,
        prefix: prefix, toolSummary: toolSummary,
        characterCount: characterCount, hasError: hasError,
        sourcePath: sourcePath, sourceFormat: format, locator: locator, sectionFlags: row["section_flags"],
        navigationIdentity: .init(sourceKey: row["source_key"], externalID: row["external_uuid"])
    )
}

private func sourceHealth(from row: Row) -> SourceHealth? {
    let agentRaw: String = row["agent"]
    guard let agent = AgentKind(rawValue: agentRaw) else { return nil }
    let rowID: Int64 = row["id"]
    let rootPath: String = row["path"]
    let fileCount: Int = row["file_count"]
    let earliest: Int64? = row["earliest"]
    let lastScan: Int64? = row["last_scan_ms"]
    let error: String? = row["resolved_error"]
    return SourceHealth(
        id: String(rowID), agent: agent, rootPath: rootPath,
        fileCount: fileCount, earliestSessionMilliseconds: earliest,
        lastScanMilliseconds: lastScan, error: error
    )
}
