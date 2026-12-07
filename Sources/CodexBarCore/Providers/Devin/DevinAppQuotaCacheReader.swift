import Foundation

#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite3)
import CSQLite3
#endif

public enum DevinAppQuotaCacheError: LocalizedError, Sendable, Equatable {
    case notFound
    case unreadable(String)
    case noQuota

    public var errorDescription: String? {
        switch self {
        case .notFound:
            "Devin Desktop quota cache not found. Open Devin Desktop and sign in, or sign in to app.devin.ai."
        case let .unreadable(message):
            "Could not read Devin Desktop's quota cache: \(message)"
        case .noQuota:
            "Devin Desktop has not cached quota usage yet. Open its usage panel, then refresh."
        }
    }
}

/// Reads the plan and quota that Devin Desktop (the former Windsurf editor) caches after each plan refresh.
/// The cache is device-local and only as fresh as Devin Desktop's last refresh.
public struct DevinAppQuotaCacheReader: Sendable {
    public struct Result: Sendable, Equatable {
        public let snapshot: DevinUsageSnapshot
        /// A cached window whose reset has passed was rolled forward to 0% used at its next reset.
        public let isEstimated: Bool
    }

    private static let keyPattern = "windsurf.reactSettings.cachedPlanInfoData:%"

    public let databaseURL: URL

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.databaseURL = Self.defaultDatabaseURL(environment: environment)
    }

    public static func defaultDatabaseURL(environment: [String: String]) -> URL {
        let home = environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Devin", isDirectory: true)
            .appendingPathComponent("User", isDirectory: true)
            .appendingPathComponent("globalStorage", isDirectory: true)
            .appendingPathComponent("state.vscdb", isDirectory: false)
    }

    public func read(now: Date = Date()) throws -> Result {
        guard FileManager.default.fileExists(atPath: self.databaseURL.path) else {
            throw DevinAppQuotaCacheError.notFound
        }
        guard let data = try self.cachedPlanInfo() else { throw DevinAppQuotaCacheError.notFound }
        let info: CachedPlanInfo
        do {
            info = try JSONDecoder().decode(CachedPlanInfo.self, from: data)
        } catch {
            throw DevinAppQuotaCacheError.unreadable("invalid plan JSON")
        }
        return try Self.result(info: info, now: now)
    }

    struct CachedPlanInfo: Decodable {
        struct Quota: Decodable {
            let dailyRemainingPercent: Double?
            let weeklyRemainingPercent: Double?
            let overageBalanceMicros: Double?
            let dailyResetAtUnix: Double?
            let weeklyResetAtUnix: Double?
            let hideDailyQuota: Bool?
            let hideWeeklyQuota: Bool?
        }

        let planName: String?
        let quota: Quota?
    }

    static func result(info: CachedPlanInfo, now: Date) throws -> Result {
        guard let quota = info.quota else { throw DevinAppQuotaCacheError.noQuota }
        var isEstimated = false
        func window(remaining: Double?, resetUnix: Double?, hidden: Bool?, period: TimeInterval) -> DevinQuotaWindow? {
            guard hidden != true, let remaining, remaining.isFinite else { return nil }
            guard let resetUnix, resetUnix.isFinite, resetUnix > 0 else {
                return DevinQuotaWindow(usedPercent: 100 - remaining)
            }
            var reset = Date(timeIntervalSince1970: resetUnix)
            guard reset <= now else { return DevinQuotaWindow(usedPercent: 100 - remaining, resetsAt: reset) }
            // The cached value predates this reset; usage since then is unknown, so it restarts from zero.
            isEstimated = true
            let periods = (now.timeIntervalSince(reset) / period).rounded(.down) + 1
            reset = reset.addingTimeInterval(periods * period)
            return DevinQuotaWindow(usedPercent: 0, resetsAt: reset)
        }

        let daily = window(
            remaining: quota.dailyRemainingPercent,
            resetUnix: quota.dailyResetAtUnix,
            hidden: quota.hideDailyQuota,
            period: 24 * 60 * 60)
        let weekly = window(
            remaining: quota.weeklyRemainingPercent,
            resetUnix: quota.weeklyResetAtUnix,
            hidden: quota.hideWeeklyQuota,
            period: 7 * 24 * 60 * 60)
        guard daily != nil || weekly != nil else { throw DevinAppQuotaCacheError.noQuota }
        let balance = quota.overageBalanceMicros.flatMap { $0.isFinite && $0 >= 0 ? $0 / 1_000_000 : nil }
        let plan = info.planName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(
            snapshot: DevinUsageSnapshot(
                daily: daily,
                weekly: weekly,
                planName: plan?.isEmpty == false ? plan : nil,
                organization: nil,
                updatedAt: now,
                overageBalance: balance),
            isEstimated: isEstimated)
    }

    /// The newest row wins when several Devin accounts have signed in on this device.
    private func cachedPlanInfo() throws -> Data? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(self.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            throw DevinAppQuotaCacheError.unreadable(message)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)

        var stmt: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key LIKE ? ORDER BY rowid DESC LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DevinAppQuotaCacheError.unreadable(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, Self.keyPattern, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else {
            if step == SQLITE_DONE { return nil }
            throw DevinAppQuotaCacheError.unreadable(String(cString: sqlite3_errmsg(db)))
        }
        switch sqlite3_column_type(stmt, 0) {
        case SQLITE_TEXT:
            return sqlite3_column_text(stmt, 0).map { Data(String(cString: $0).utf8) }
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(stmt, 0))
            guard count > 0, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
            return Data(bytes: bytes, count: count)
        default:
            return nil
        }
    }
}
