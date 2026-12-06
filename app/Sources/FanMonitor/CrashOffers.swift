import Foundation
import Observation
import SQLite3

/// Keep the parsed summary with the offer. A later crash or a rotated file cannot change what the user reviews.
struct CrashIncident: Sendable, Equatable {
    let id: String
    let summary: CrashSummary

    /// One extra byte distinguishes an oversized crash. Open without following links or waiting on special files.
    static func readFile(_ path: String, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return try? file.read(upToCount: limit + 1)
    }

    static func discover(_ sources: DiagnosticSources) -> [Self] {
        let directory = "/Library/Logs/DiagnosticReports"
        var incidents: [Self] = []
        for folder in [sources.home + directory, directory] {
            for file in sources.list(folder) ?? [] where file.name.hasSuffix(".ips") {
                guard let program = ["FanMonitor", "Fan Monitor", "fancurve"].first(where: { file.name.hasPrefix($0 + "-") }),
                      let data = sources.read(folder + "/" + file.name, 4 << 20) else { continue }
                guard let newline = data.prefix(64 << 10).firstIndex(of: 10),
                      let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
                      let name = (header["app_name"] ?? header["name"]) as? String,
                      name.replacingOccurrences(of: " ", with: "") == program.replacingOccurrences(of: " ", with: "") else { continue }
                let summary: CrashSummary
                if data.count > 4 << 20 {
                    guard header["bug_type"] as? String == "309" else { continue }
                    summary = CrashSummary(process: name, date: file.modified, exception: "Unavailable (report exceeds 4 MiB)",
                                           termination: "unknown", frames: [])
                } else {
                    guard let parsed = CrashSummary.parse(String(decoding: data, as: UTF8.self), process: name, date: file.modified) else { continue }
                    summary = parsed
                }
                let incident = (header["incident_id"] as? String).flatMap(UUID.init(uuidString:))
                incidents.append(Self(id: incident?.uuidString ?? file.name, summary: summary))
            }
        }
        var seen = Set<String>()
        return incidents.sorted {
            $0.summary.date == $1.summary.date ? $0.id < $1.id : $0.summary.date > $1.summary.date
        }.filter { seen.insert($0.id).inserted }
    }
}

@MainActor
@Observable
final class CrashOffers {
    private let defaults: UserDefaults
    private var pending: [CrashIncident] = []
    private(set) var showing: CrashIncident?
    var disabled: Bool { defaults.bool(forKey: "crashOffersDisabled") }
    var waiting: Bool { !pending.isEmpty && showing == nil }

    private let historyURL: URL
    init(defaults: UserDefaults = .standard,
         historyURL: URL = URL.applicationSupportDirectory.appending(path: "FanMonitor/offered-crashes.sqlite")) {
        self.defaults = defaults
        self.historyURL = historyURL
    }

    /// How many offers the index remembers: the newest. A crash older than those is offered again if its report comes back.
    static let limit = 200

    // One row per offer preserves exact deduplication even if an archived report comes back.
    // Close the index after each batch. No history or database descriptor stays in the monitor.
    private func withIndex<T>(_ body: (OpaquePointer) -> T?) -> T? {
        let directory = historyURL.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { return nil }
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(historyURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let db = handle else { return nil }
        sqlite3_busy_timeout(db, 100)
        guard sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS offered (id TEXT PRIMARY KEY, n INTEGER) WITHOUT ROWID", nil, nil, nil) == SQLITE_OK
        else { return nil }
        // An index from before the cap has no order: it gets the column, and its rows count as the oldest. Refused when the column is there.
        sqlite3_exec(db, "ALTER TABLE offered ADD COLUMN n INTEGER", nil, nil, nil)
        if let legacy = defaults.stringArray(forKey: "offeredCrashIDs") {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return nil }
            for id in legacy.suffix(Self.limit) {
                guard Self.record(db, id) != nil else { return nil } // close rolls back
            }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { return nil }
            defaults.removeObject(forKey: "offeredCrashIDs")
        }
        return body(db)
    }

    private static let insert = "INSERT OR IGNORE INTO offered VALUES (?, (SELECT COALESCE(MAX(n), 0) + 1 FROM offered))"
    private static let prune = "DELETE FROM offered WHERE id NOT IN (SELECT id FROM offered ORDER BY n DESC LIMIT \(limit))"

    /// Remembers the offer and forgets the ones past `limit`: true when the crash was not in the index, nil when it could not be written.
    private static func record(_ db: OpaquePointer, _ id: String) -> Bool? {
        guard step(db, insert, id) == SQLITE_DONE else { return nil }
        let new = sqlite3_changes(db) == 1
        sqlite3_exec(db, prune, nil, nil, nil)
        return new
    }

    private static func step(_ db: OpaquePointer, _ sql: String, _ id: String) -> Int32 {
        id.withCString { text in
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            let prepared = sqlite3_prepare_v2(db, sql, -1, &query, nil)
            guard prepared == SQLITE_OK else { return prepared }
            let bound = sqlite3_bind_text(query, 1, text, -1, nil)
            return bound == SQLITE_OK ? sqlite3_step(query) : bound
        }
    }

    func load(_ incidents: [CrashIncident]) {
        pending = []
        guard !disabled, !incidents.isEmpty || defaults.object(forKey: "offeredCrashIDs") != nil else { return }
        pending = withIndex { db -> [CrashIncident]? in
            var unseen: [CrashIncident] = []
            for incident in incidents {
                switch Self.step(db, "SELECT 1 FROM offered WHERE id = ?", incident.id) {
                case SQLITE_DONE: unseen.append(incident)
                case SQLITE_ROW: break
                default: return nil
                }
            }
            return unseen
        } ?? []
    }

    func present(busy: Bool) {
        guard !busy, !disabled else { return }
        while let incident = pending.first {
            guard let inserted = withIndex({ db in Self.record(db, incident.id) }) else { return }
            pending.removeFirst()
            if inserted {
                showing = incident
                return
            }
        }
    }

    func dismiss(never: Bool = false) {
        showing = nil
        if never {
            defaults.set(true, forKey: "crashOffersDisabled")
            pending.removeAll()
        }
    }
}
