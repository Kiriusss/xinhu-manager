import Foundation
import SQLite3

@main
enum CCUsageSmoke {
    static func main() throws {
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let url = folder.appendingPathComponent("cc-switch.db")
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let now = cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12))!
        let day = cal.startOfDay(for: now)
        let next = cal.date(byAdding: .day, value: 1, to: day)!
        let start = Int(day.timeIntervalSince1970)
        let end = Int(now.timeIntervalSince1970)
        func load(_ p: CCUsage.Period) throws -> CCUsage {
            try CCUsage.load(p, database: url, now: now)
        }
        do { _ = try load(.today); fatalError("Missing database must not open") } catch {}
        precondition(!fm.fileExists(atPath: url.path))

        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) { precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("PRAGMA journal_mode=WAL")
        do { _ = try load(.week); fatalError("Incompatible database must not open") } catch {}
        run("""
            CREATE TABLE proxy_request_logs (
                request_id TEXT PRIMARY KEY, app_type TEXT, model TEXT, request_model TEXT,
                input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,
                cache_creation_tokens INTEGER, input_token_semantics INTEGER,
                total_cost_usd TEXT, status_code INTEGER, created_at INTEGER, data_source TEXT
            );
            CREATE TABLE usage_daily_rollups (
                date TEXT, app_type TEXT, request_count INTEGER, total_cost_usd TEXT,
                input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER,
                cache_creation_tokens INTEGER, input_token_semantics INTEGER
            );
            """)
        let empty = try load(.today)
        precondition(empty.buckets.count == Int(next.timeIntervalSince(day)) / 3600)
        precondition(empty.totals.tokens == 0 && empty.totals.hitRate == 0)
        precondition(empty.buckets.first?.date == day && empty.buckets.last?.date == next.addingTimeInterval(-3600))

        // Imported records s1/s2 mirror their respective proxy records; s3 is outside 10 minutes.
        run("""
            INSERT INTO proxy_request_logs VALUES
            ('p1','codex','mapped','vendor/alias',100,10,60,10,1,'0.20',200,\(start),'proxy'),
            ('s1','codex','ALIAS',NULL,100,10,60,0,1,'0.20',200,\(start+600),'codex_session'),
            ('p2','claude-desktop','vendor/msg',NULL,20,4,5,7,1,'0.30',200,\(start+10),'proxy'),
            ('s2','claude','msg',NULL,20,4,5,7,2,'0.30',200,\(start+20),'session_log'),
            ('s3','codex','alias',NULL,100,10,60,0,1,'0.60',200,\(start+601),'codex_session'),
            ('s4','gemini','model',NULL,22,3,8,2,0,'0.40',200,\(end),'gemini_session'),
            ('future','codex','model',NULL,4,3,0,0,2,'1',200,\(end+1),'proxy'),
            ('yesterday','codex','model',NULL,4,3,3,2,2,'1',200,\(start-1),'proxy'),
            ('lastWeek','codex','model',NULL,4,3,0,0,2,'1',200,\(start-7*86400),'proxy');
            INSERT INTO usage_daily_rollups VALUES
            ('2026-01-01','codex',100,'10.00',200,20,100,5,2),
            ('2026-03-08','codex',23,'9.00',100,15,0,0,2);
            """)
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let initial = try Data(contentsOf: wal)
        let today = try load(.today)
        let t = today.totals
        precondition(t.requests == 4 && abs(t.cost - 1.5) < 0.001)
        precondition(t.input == 104 && t.output == 27 && t.read == 133 && t.created == 19)
        precondition(t.tokens == 283 && abs(t.hitRate - 100.0 * 133 / 256) < 0.0001)
        precondition(today.buckets[0].totals.requests == 3 && today.buckets[1].totals.requests == 0)
        precondition(today.buckets.last?.totals.tokens == 0)
        let week = try load(.week), month = try load(.month), all = try load(.all)
        precondition(week.buckets.count == 7 && week.totals.requests == 5 && week.totals.tokens == 295)
        precondition(month.buckets.count == 30 && month.totals.requests == 6 && month.totals.tokens == 302)
        precondition(all.buckets.count == 67 && all.totals.requests == 106 && all.totals.tokens == 627)
        precondition(all.buckets[0].totals.requests == 100 && all.buckets[1].totals.tokens == 0)
        precondition(all.buckets.last?.totals.tokens == t.tokens)
        let final = try Data(contentsOf: wal)
        precondition(initial == final)
        print("PASS CC Switch read-only WAL, de-duplication, normalized tokens, cache hit rate, history, local days and \(today.buckets.count) hourly buckets")
        run("""
            CREATE TABLE providers (id TEXT, app_type TEXT, name TEXT, PRIMARY KEY(id, app_type));
            CREATE INDEX detail_order ON proxy_request_logs(created_at);
            ALTER TABLE proxy_request_logs ADD COLUMN provider_id TEXT DEFAULT 'for-tests';
            ALTER TABLE proxy_request_logs ADD COLUMN first_token_ms INTEGER;
            ALTER TABLE proxy_request_logs ADD COLUMN latency_ms INTEGER DEFAULT 0;
            INSERT INTO providers VALUES ('for-tests','codex','测试服务'), ('for-tests','gemini','本地示例');
            """)
        let logs = try CCUsage.recent(limit: 50, database: url)
        precondition(logs.count == 7 && Set(logs.map(\.id)).count == 7)
        precondition(logs[1].app == "Gemini" && logs[1].provider == "本地示例" && logs[1].input == 14)
        precondition(logs[2].input == 40 && logs[3].app == "Claude Desktop" && logs[4].input == 30)
        precondition(logs[4].provider == "测试服务" && logs[4].read == 60 && logs[4].cost == 0.20)
        precondition(logs.allSatisfy { $0.firstTokenMS == nil && $0.speed == nil })
        let zero = try CCUsage.recent(limit: 0, database: url)
        precondition(zero.isEmpty)
        run("""
            INSERT INTO proxy_request_logs VALUES
            ('r1','codex','a',NULL,1,100,0,0,2,'0',200,\(end+2),'proxy','for-tests',300,2300),
            ('r2','codex','b',NULL,1,200,0,0,2,'0',200,\(end+2),'codex_session','_codex_session',800,2000),
            ('r3','codex','c',NULL,1,99,0,0,2,'0',200,\(end+2),'proxy','for-tests',300,1300),
            ('r4','codex','d',NULL,1,1001,0,0,2,'0',200,\(end+2),'proxy','for-tests',300,400),
            ('r5','codex','e',NULL,1,100,0,0,2,'0',501,\(end+2),'proxy','for-tests',300,1300),
            ('r6','codex','https://example.invalid',NULL,1,200,0,0,2,'0',200,\(end+2),'proxy','hidden',-1,1500);
            INSERT INTO providers VALUES ('hidden','codex','api.example.invalid');
            """)
        let beforeLogs = try Data(contentsOf: wal)
        let recent = try CCUsage.recent(database: url)
        let more = try CCUsage.recent(limit: 6, database: url)
        precondition(recent.count == 5 && recent == Array(more.prefix(5)))
        precondition(recent.first?.date == now.addingTimeInterval(2))
        precondition(recent[0].model == "未知模型" && recent[0].provider == "未标注" && recent[0].firstTokenMS == nil)
        precondition(recent[1].status == 501 && recent.prefix(4).allSatisfy { $0.speed == nil })
        precondition(recent[4].speedEstimated && recent[4].speed == 100 && recent[4].provider == "Codex (Session)")
        precondition(more[5].speed == 50 && !more[5].speedEstimated && more[5].firstTokenMS == 300)
        let afterLogs = try Data(contentsOf: wal)
        precondition(beforeLogs == afterLogs)
        print("PASS recent logs: stable order and IDs, de-duplication, redaction, provider names, TTFT, speed and estimates")
        if CommandLine.arguments.contains("--live") {
            let begin = Date()
            for _ in 0..<10 {
                let samples = try CCUsage.recent()
                precondition(samples.count <= 5 && Set(samples.map(\.id)).count == samples.count)
                precondition(zip(samples, samples.dropFirst()).allSatisfy { $0.date >= $1.date })
            }
            print("PASS live recent log query, average ms", Date().timeIntervalSince(begin) * 100)
            for period in CCUsage.Period.allCases {
                let result = try CCUsage.load(period)
                precondition(result.buckets.reduce(Int64(0)) { $0 + $1.totals.requests } == result.totals.requests)
                precondition(result.buckets.reduce(Int64(0)) { $0 + $1.totals.tokens } == result.totals.tokens)
                print("PASS live CC Switch", period.rawValue, result.buckets.count, "buckets")
            }
        }
    }
}
