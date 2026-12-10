//
//  UnattributedRequestMigration.swift
//  TraceCore
//
//  One-time repair for captured requests that were stored without a session identity.
//
//  Discussion: Older builds wrote request rows whose `session_id` was empty. The home
//  screen lists only the current session, so those rows were on disk but invisible.
//  This migration files each of them under a historical session by time — the session
//  whose interval covers the request timestamp, otherwise the nearest earlier session.
//
//  Guarantees:
//  - No row is inserted or deleted. Only the session identity changes, in the column
//    and inside the JSON payload, because readers use both.
//  - Idempotent: completion is recorded in `storage_metadata` and the scan is skipped.
//  - The database file is copied into `backups/` before the first row is touched. If the
//    backup cannot be written, nothing is modified.
//

import Foundation
import GRDB
import OSLog

public enum UnattributedRequestMigration {
    /// `storage_metadata` key whose presence marks the migration as completed.
    public static let markerKey = "migration.unattributed_requests_v1"

    public struct Report: Codable, Equatable, Sendable {
        public let ranAt: Date
        public let databasePath: String
        public let backupPath: String?
        /// Requests whose `session_id` was empty before the migration.
        public let unattributedBefore: Int
        /// Rows that received a session identity.
        public let attributedRows: Int
        /// Rows left untouched because no historical session could be named.
        public let skippedRows: Int
        public let sessionsUsed: Int
        public let totalRowsBefore: Int
        public let totalRowsAfter: Int
    }

    // MARK: - Entry point

    /// Runs the migration at most once per database.
    ///
    /// - Returns: The report when the migration ran, `nil` when it was already complete,
    ///   nothing needed repair, or the database / backup was unavailable.
    @discardableResult
    public static func run(
        storage: AppGroupStorage = .shared,
        reportURL: URL? = nil
    ) -> Report? {
        let pool: DatabasePool
        do {
            pool = try storage.withDatabase { $0 }
        } catch {
            CoreLog.storage.error("event=storage.unattributed_migration outcome=skipped reason=database_unavailable")
            return nil
        }
        if isCompleted(pool) {
            CoreLog.storage.info("event=storage.unattributed_migration outcome=skipped reason=already_completed")
            return nil
        }

        let rows: [(id: String, timestamp: Date)] = (try? pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, timestamp FROM network_requests
                WHERE session_id IS NULL OR session_id = ''
                ORDER BY timestamp ASC, id ASC
                """).map { row in
                let id: String = row["id"]
                let timestampValue: Double = row["timestamp"]
                return (id: id, timestamp: Date(timeIntervalSince1970: timestampValue))
            }
        }) ?? []

        let totalBefore = (try? pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM network_requests") }) ?? 0

        let path = pool.path ?? "<unavailable>"
        // Nothing to repair. Record completion so the scan is never repeated.
        guard !rows.isEmpty else {
            writeReport(Report(
                ranAt: Date(), databasePath: path, backupPath: nil,
                unattributedBefore: 0, attributedRows: 0, skippedRows: 0,
                sessionsUsed: 0, totalRowsBefore: totalBefore, totalRowsAfter: totalBefore
            ), to: reportURL)
            markCompleted(pool)
            return nil
        }

        // Back up before the first write. Without a way back, nothing is modified.
        guard let backupURL = makeBackup(of: pool) else { return nil }

        let plan = buildPlan(rows: rows, sessions: loadSessionIntervals(pool))
        do {
            try pool.write { db in
                let decoder = JSONCoding.makeDecoder()
                let encoder = JSONCoding.makeEncoder()
                for assignment in plan.assignments {
                    // Re-read under the write lock and re-check the guard, so a concurrent
                    // writer cannot have this row attributed twice.
                    guard let row = try Row.fetchOne(
                        db,
                        sql: "SELECT payload FROM network_requests WHERE id = ? AND (session_id IS NULL OR session_id = '')",
                        arguments: [assignment.requestID]
                    ) else { continue }
                    let payload: Data = row["payload"]
                    guard var request = try? decoder.decode(NetworkRequest.self, from: payload) else { continue }
                    guard let sessionUUID = UUID(uuidString: assignment.sessionID) else { continue }
                    request.sessionId = sessionUUID
                    guard let encoded = try? encoder.encode(request) else { continue }
                    try db.execute(
                        sql: "UPDATE network_requests SET session_id = ?, payload = ?, updated_at = ? WHERE id = ?",
                        arguments: [assignment.sessionID, encoded, Date().timeIntervalSince1970, assignment.requestID]
                    )
                }
            }
        } catch {
            CoreLog.storage.error(
                "event=storage.unattributed_migration outcome=failure stage=write error=\(String(describing: error), privacy: .public)"
            )
            return nil
        }

        let totalAfter = (try? pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM network_requests") }) ?? totalBefore
        let report = Report(
            ranAt: Date(), databasePath: path, backupPath: backupURL.path,
            unattributedBefore: rows.count, attributedRows: plan.assignments.count,
            skippedRows: rows.count - plan.assignments.count,
            sessionsUsed: plan.sessionsUsed, totalRowsBefore: totalBefore, totalRowsAfter: totalAfter
        )
        writeReport(report, to: reportURL)
        markCompleted(pool)
        CoreLog.storage.info(
            "event=storage.unattributed_migration outcome=success attributed=\(report.attributedRows) skipped=\(report.skippedRows) sessions=\(report.sessionsUsed) rows_before=\(report.totalRowsBefore) rows_after=\(report.totalRowsAfter)"
        )
        return report
    }

    // MARK: - Planning

    struct Plan: Sendable {
        var assignments: [(requestID: String, sessionID: String)] = []
        var sessionsUsed: Int = 0
    }

    /// A closed interval and the session it belongs to.
    struct Interval: Sendable {
        let sessionID: String
        let start: Date
        let end: Date
    }

    /// Assigns each unattributed request to a session by time.
    ///
    /// A request that falls inside a session interval is filed there, otherwise under the
    /// latest session that started before it. A request that predates every session is left
    /// alone rather than filed under an unrelated one.
    static func buildPlan(rows: [(id: String, timestamp: Date)], sessions: [Interval]) -> Plan {
        var plan = Plan()
        let ordered = sessions.sorted { $0.start < $1.start }
        guard !ordered.isEmpty else { return plan }

        var usedSessions = Set<String>()
        for row in rows {
            guard let match = session(for: row.timestamp, in: ordered) else { continue }
            plan.assignments.append((row.id, match))
            usedSessions.insert(match)
        }
        plan.sessionsUsed = usedSessions.count
        return plan
    }

    /// The session a request belongs to, or `nil` when none can be named without guessing.
    static func session(for timestamp: Date, in sessions: [Interval]) -> String? {
        let ordered = sessions.sorted { $0.start < $1.start }
        if let covering = ordered.first(where: { $0.start <= timestamp && timestamp <= $0.end }) {
            return covering.sessionID
        }
        if let earlier = ordered.last(where: { $0.start <= timestamp }) {
            return earlier.sessionID
        }
        return nil
    }

    // MARK: - Session intervals

    private static func loadSessionIntervals(_ pool: DatabasePool) -> [Interval] {
        let rows = (try? pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, start_time, payload FROM capture_sessions ORDER BY start_time ASC")
        }) ?? []
        let decoder = JSONCoding.makeDecoder()
        var intervals: [Interval] = []
        for row in rows {
            let id: String = row["id"]
            let start = Date(timeIntervalSince1970: (row["start_time"] as? Double) ?? 0)
            var end = start
            if let payload: Data = row["payload"],
               let session = try? decoder.decode(CaptureSession.self, from: payload) {
                end = session.endTime ?? start
            }
            intervals.append(Interval(sessionID: id, start: start, end: end))
        }
        return intervals
    }

    // MARK: - Backup

    /// Copies the database file next to itself. Returns the destination on success.
    private static func makeBackup(of pool: DatabasePool) -> URL? {
        guard let poolPath = pool.path else { return nil }
        let source = URL(fileURLWithPath: poolPath)
        let backups = source.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            let destination = backups.appendingPathComponent(
                "trace-before-unattributed-\(Int(Date().timeIntervalSince1970)).sqlite"
            )
            try FileManager.default.copyItem(at: source, to: destination)
            return destination
        } catch {
            CoreLog.storage.error(
                "event=storage.unattributed_migration outcome=skipped reason=backup_failed error=\(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }

    // MARK: - Completion marker and report

    private static func isCompleted(_ pool: DatabasePool) -> Bool {
        (try? pool.read { db in
            try String.fetchOne(
                db, sql: "SELECT value FROM storage_metadata WHERE key = ?", arguments: [markerKey]
            ) != nil
        }) ?? false
    }

    private static func markCompleted(_ pool: DatabasePool) {
        _ = try? pool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO storage_metadata (key, value, updated_at) VALUES (?, ?, ?)",
                arguments: [markerKey, "completed", Date().timeIntervalSince1970]
            )
        }
    }

    private static func writeReport(_ report: Report, to override: URL?) {
        let url = override
            ?? AppGroupStorage.shared.containerURL?.appendingPathComponent("migration-report.json")
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(report) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
