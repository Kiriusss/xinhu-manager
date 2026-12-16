import Foundation
import SQLite3

/// CC Switch owns ingestion, pricing and retention. Read each snapshot, including
/// committed WAL rows, with a single SELECT. Only provider display names are needed.
struct CCUsage: Sendable {
    enum Period: String, CaseIterable, Sendable {
        case today = "当天", week = "近 7 天", month = "近 30 天", all = "全部"
    }

    struct Totals: Sendable {
        let cost: Double
        let requests, input, output, read, created: Int64
        var tokens: Int64 { input + output + read + created }
        var hitRate: Double {
            let cacheable = input + read + created
            return cacheable > 0 ? 100 * Double(read) / Double(cacheable) : 0
        }
        fileprivate static let zero = Totals(cost: 0, requests: 0, input: 0, output: 0, read: 0, created: 0)

        fileprivate func adding(_ other: Totals) throws -> Totals {
            var remaining = Int64.max - tokens
            for n in [other.input, other.output, other.read, other.created] {
                guard n >= 0 && n <= remaining else { throw Failure.incompatible }
                remaining -= n
            }
            guard other.requests >= 0, other.requests <= Int64.max - requests,
                  (cost + other.cost).isFinite else { throw Failure.incompatible }
            return Totals(cost: cost + other.cost, requests: requests + other.requests,
                          input: input + other.input, output: output + other.output,
                          read: read + other.read, created: created + other.created)
        }
    }

    struct Bucket: Sendable {
        let date: Date
        let totals: Totals
    }
    let totals: Totals
    let buckets: [Bucket]

    private enum Failure: LocalizedError {
        case unavailable, incompatible, busy
        var errorDescription: String? {
            switch self {
            case .unavailable: "无法读取用量数据库，请先打开 CC Switch。"
            case .incompatible: "用量数据格式不兼容，请在 CC Switch 中查看。"
            case .busy: "用量数据库繁忙，请稍后刷新。"
            }
        }
    }

    private static var liveDatabase: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cc-switch/cc-switch.db")
    }

    static func load(_ period: Period) throws -> CCUsage {
        try load(period, database: liveDatabase, now: Date())
    }

    static func load(_ period: Period, database: URL, now: Date) throws -> CCUsage {
        try Task.checkCancellation()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.startOfDay(for: now)
        let offset = period == .week ? -6 : period == .month ? -29 : 0
        guard let start = calendar.date(byAdding: .day, value: offset, to: today),
              let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { throw Failure.incompatible }
        let from = period == .all ? 0 : Int64(start.timeIntervalSince1970)
        let until = Int64(now.timeIntervalSince1970)

        var sum = Totals.zero
        var values = [Date: Totals]()
        try read(database, query(hourly: period == .today), bindings: [from, until]) { stmt in
            guard sqlite3_column_type(stmt, 0) == SQLITE_INTEGER else { throw Failure.incompatible }
            let date = Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 0)))
            let row = Totals(cost: sqlite3_column_double(stmt, 1), requests: sqlite3_column_int64(stmt, 2),
                             input: sqlite3_column_int64(stmt, 3), output: sqlite3_column_int64(stmt, 4),
                             read: sqlite3_column_int64(stmt, 5), created: sqlite3_column_int64(stmt, 6))
            sum = try sum.adding(row)
            values[date] = row
        }

        // The entire day is visible in the tray. Future hours have no requests yet.
        var cursor = period == .all ? values.keys.min() ?? today : start
        var buckets = [Bucket]()
        while cursor < tomorrow {
            buckets.append(Bucket(date: cursor, totals: values[cursor] ?? .zero))
            guard let next = calendar.date(byAdding: period == .today ? .hour : .day, value: 1, to: cursor),
                  next > cursor else { throw Failure.incompatible }
            cursor = next
        }
        return CCUsage(totals: sum, buckets: buckets)
    }

    private static func read(_ database: URL, _ sql: String, bindings: [Int64],
                             row: (OpaquePointer) throws -> Void) throws {
        try Task.checkCancellation()
        guard database.isFileURL, !database.path.utf8.contains(0) else { throw Failure.unavailable }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW
        let status = sqlite3_open_v2(database.path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard status == SQLITE_OK, let db = handle else { throw Failure.unavailable }
        sqlite3_busy_timeout(db, 250)
        sqlite3_progress_handler(db, 10000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK, let stmt = statement else { throw failure(prepared) }
        for (index, value) in bindings.enumerated() {
            guard sqlite3_bind_int64(stmt, Int32(index + 1), value) == SQLITE_OK else { throw Failure.incompatible }
        }
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure(step) }
            try row(stmt)
        }
    }

    private static func failure(_ code: Int32) -> Error {
        switch code {
        case SQLITE_BUSY, SQLITE_LOCKED: Failure.busy
        case SQLITE_INTERRUPT: CancellationError()
        case SQLITE_ERROR, SQLITE_NOTADB, SQLITE_CORRUPT: Failure.incompatible
        default: Failure.unavailable
        }
    }

    // v4.0.52 services/sql_helpers.rs: legacy inputs include cache reads,
    // total inputs include reads and writes, normalized inputs include neither.
    private static let fresh = """
        CASE WHEN app_type IN ('codex','gemini','grokbuild','agy') THEN
          CASE WHEN input_token_semantics = 1 AND input_tokens >= cache_read_tokens + cache_creation_tokens
               THEN input_tokens - cache_read_tokens - cache_creation_tokens
               WHEN input_token_semantics = 0 AND input_tokens >= cache_read_tokens
               THEN input_tokens - cache_read_tokens ELSE input_tokens END
        ELSE input_tokens END
        """

    // A session import can describe an already-counted, successful proxy request.
    // Keep cross-source matching and all private identifiers inside SQLite.
    private static var duplicate: String {
        func model(_ field: String) -> String {
            let name = "trim(\(field))"
            let prefix = "rtrim(\(name), replace(\(name), '/', ''))"
            return "nullif(lower(substr(\(name), length(\(prefix))+1)), '')"
        }
        let session = model("l.model"), alias = model("p.request_model")
        return """
            coalesce(l.data_source,'proxy') IN ('session_log','codex_session','gemini_session','opencode_session')
            AND EXISTS (SELECT 1 FROM proxy_request_logs p
              WHERE p.app_type IN (l.app_type, CASE l.app_type WHEN 'claude' THEN 'claude-desktop' ELSE l.app_type END)
                AND coalesce(p.data_source,'proxy') = 'proxy' AND p.status_code BETWEEN 200 AND 299
                AND p.created_at BETWEEN l.created_at - 600 AND l.created_at + 600
                AND p.input_tokens = l.input_tokens AND p.output_tokens = l.output_tokens
                AND p.cache_read_tokens = l.cache_read_tokens
                AND (p.cache_creation_tokens = l.cache_creation_tokens
                     OR (l.cache_creation_tokens = 0 AND l.data_source <> 'session_log')
                     OR (p.cache_creation_tokens = 0 AND p.input_token_semantics = 0 AND l.data_source = 'codex_session'))
                AND (lower(trim(p.model)) = 'unknown' OR lower(trim(l.model)) = 'unknown'
                     OR \(session) = \(model("p.model"))
                     OR (\(alias) = \(session) AND \(alias) <> 'unknown' AND (
                         (l.data_source = 'codex_session' AND l.app_type = 'codex') OR
                         (l.data_source = 'session_log' AND l.app_type = 'claude' AND p.request_id NOT LIKE 'session:%')))))
            """
    }

    private static func query(hourly: Bool) -> String {
        let key = hourly ? "?1 + (l.created_at - ?1) / 3600 * 3600"
                         : "unixepoch(l.created_at,'unixepoch','localtime','start of day','utc')"
        // Rollups contain retired rows and only cover complete local calendar days.
        let archive = hourly ? "" : """
            UNION ALL
            SELECT unixepoch(date,'utc'), CAST(total_cost_usd AS REAL), request_count,
                   \(fresh), output_tokens, cache_read_tokens, cache_creation_tokens
            FROM usage_daily_rollups
            WHERE date >= date(?1,'unixepoch','localtime') AND date < date(?2,'unixepoch','localtime')
            """
        return """
            WITH usage(bucket, charge, n, i, o, r, c) AS (
              SELECT \(key), CAST(total_cost_usd AS REAL), 1, \(fresh), output_tokens,
                     cache_read_tokens, cache_creation_tokens
              FROM proxy_request_logs l
              WHERE l.created_at BETWEEN ?1 AND ?2 AND NOT (\(duplicate))
              \(archive)
            )
            SELECT bucket, sum(charge), sum(n), sum(i), sum(o), sum(r), sum(c)
            FROM usage GROUP BY bucket
            """
    }
}

extension CCUsage {
    struct LogEntry: Identifiable, Equatable, Sendable {
        let id: Int64   // Local row number only, never a request or session identifier.
        let date: Date
        let app, provider, model: String
        let cost: Double
        let input, output, read: Int64
        let status: Int
        let firstTokenMS: Int64?
        let speed: Double?
        let imported: Bool
        var speedEstimated: Bool { imported && speed != nil }
    }

    static func recent(limit: Int = 5) throws -> [LogEntry] {
        try recent(limit: limit, database: liveDatabase)
    }

    static func recent(limit: Int = 5, database: URL) throws -> [LogEntry] {
        guard limit > 0 else { return [] }
        var entries = [LogEntry]()
        try read(database, recentQuery, bindings: [Int64(min(limit, 100))]) { stmt in
            func number(_ index: Int32) -> Int64 { sqlite3_column_int64(stmt, index) }
            let app = appNames[label(stmt, 2)] ?? "其他"
            let name = label(stmt, 3)
            let model = label(stmt, 4)
            let cost = sqlite3_column_double(stmt, 5)
            let status = Int(number(9))
            let output = number(7)
            let first = sqlite3_column_type(stmt, 10) == SQLITE_INTEGER && number(10) >= 0 ? number(10) : nil
            let imported = number(12) != 0
            let source = number(13) != 0 ? "OAuth" : "Session"
            let fallback = imported ? "\(app) (\(source))" : "未标注"
            let speed = generationSpeed(imported: imported, status: status, output: output,
                                        latency: number(11), first: first)
            entries.append(LogEntry(id: number(0), date: Date(timeIntervalSince1970: Double(number(1))),
                                    app: app, provider: name.isEmpty ? fallback : name,
                                    model: model.isEmpty ? "未知模型" : model, cost: cost.isFinite ? cost : 0,
                                    input: number(6), output: output, read: number(8), status: status,
                                    firstTokenMS: first, speed: speed, imported: imported))
        }
        return entries
    }

    // The descending created_at index also orders rowid ties. Stop as soon as
    // the panel is full, avoiding a separate count or scan of the entire history.
    private static let recentQuery = """
        SELECT l.rowid, l.created_at, l.app_type,
               (SELECT d.name FROM providers d WHERE d.id=l.provider_id AND d.app_type=l.app_type),
               l.model, CAST(l.total_cost_usd AS REAL), \(fresh), l.output_tokens, l.cache_read_tokens,
               l.status_code, l.first_token_ms, l.latency_ms,
               coalesce(l.data_source,'proxy') <> 'proxy', l.provider_id = '_dsh_account_session'
        FROM proxy_request_logs l
        WHERE NOT (\(duplicate))
        ORDER BY l.created_at DESC, l.rowid DESC LIMIT ?1
        """

    private static let appNames = [
        "codex": "Codex", "claude": "Claude Code", "claude-desktop": "Claude Desktop",
        "gemini": "Gemini", "opencode": "OpenCode", "grokbuild": "Grok Build",
        "agy": "Antigravity", "kimi": "Kimi Code", "copilot": "Copilot CLI",
        "workbuddy": "WorkBuddy", "codebuddy": "CodeBuddy", "dsh": "DeepSeek Harness",
        "qoder": "Qoder CLI", "qoder-cn": "Qoder CLI CN", "mcode": "MiniMax Code",
        "pi": "Pi", "zcode": "ZCode", "omp": "Oh My Pi"
    ]

    // Dynamic labels may be user-edited. Do not surface addresses, long opaque
    // values, control characters or common credential forms as tray labels.
    private static func label(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard sqlite3_column_type(stmt, index) == SQLITE_TEXT,
              sqlite3_column_bytes(stmt, index) <= 384, let bytes = sqlite3_column_text(stmt, index)
        else { return "" }
        let value = String(cString: bytes).trimmingCharacters(in: .whitespaces)
        let sensitive = #"(?i)[:@=?#&\p{C}]|(?:\d{1,3}\.){3}\d{1,3}|\.[a-z]{2,}\b|\b(?:sk[-_]|bearer\s|localhost\b)|[a-z0-9_-]{40,}"#
        guard value.count <= 96, value.range(of: sensitive, options: .regularExpression) == nil else { return "" }
        return value
    }

    // CC Switch 4.0.52: proxy timings exclude TTFT. Session imports only
    // estimate end-to-end throughput, with a higher minimum sample size.
    private static func generationSpeed(imported: Bool, status: Int, output: Int64,
                                        latency: Int64, first: Int64?) -> Double? {
        guard (200..<300).contains(status), latency >= 0 else { return nil }
        let duration: Int64
        if imported {
            guard output >= 200, latency >= 1000 else { return nil }
            duration = latency
        } else {
            guard let first, output >= 100, latency - first >= 100 else { return nil }
            duration = latency - first
        }
        let rate = Double(output) * 1000 / Double(duration)
        return rate <= 10_000 ? rate : nil
    }
}
