import CodexBarCore
import Foundation

/// Codex account usage that never reaches this Mac's session logs (cloud sessions, other devices).
/// The account's daily totals are read once a day, on the first refresh after 01:00 local time,
/// and the gap to local usage joins the Codex history window totals.
@MainActor
extension UsageStore {
    nonisolated static let codexAccountUsageRefreshHour = 1
    nonisolated static let codexAccountUsageRetryInterval: TimeInterval = 30 * 60

    func refreshCodexAccountUsageIfDue(now: Date = Date()) {
        guard !SettingsStore.isRunningTests else { return }
        self.loadCodexAccountDailyTokensFromDiskIfNeeded()
        guard self.codexAccountUsageTask == nil,
              self.isEnabled(.codex),
              self.settings.isCostUsageEffectivelyEnabled(for: .codex),
              Self.codexAccountUsageIsDue(
                  lastFetchedAt: self.codexAccountDailyTokens?.fetchedAt,
                  lastAttemptAt: self.codexAccountUsageLastAttemptAt,
                  now: now)
        else { return }
        self.codexAccountUsageLastAttemptAt = now
        let fetcher = self.codexFetcher
        self.codexAccountUsageTask = Task { @MainActor [weak self] in
            let result = try? await fetcher.loadAccountDailyTokens()
            guard let self else { return }
            self.codexAccountUsageTask = nil
            guard let result, !result.buckets.isEmpty else { return }
            self.codexAccountDailyTokens = result
            Self.saveCodexAccountDailyTokens(result)
        }
    }

    /// Due once per day after 01:00; failed reads retry every 30 minutes.
    nonisolated static func codexAccountUsageIsDue(
        lastFetchedAt: Date?,
        lastAttemptAt: Date?,
        now: Date,
        calendar: Calendar = .current) -> Bool
    {
        if let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < Self.codexAccountUsageRetryInterval {
            return false
        }
        guard let lastFetchedAt else { return true }
        guard var boundary = calendar.date(
            bySettingHour: Self.codexAccountUsageRefreshHour,
            minute: 0,
            second: 0,
            of: now)
        else { return false }
        if boundary > now {
            guard let previous = calendar.date(byAdding: .day, value: -1, to: boundary) else { return false }
            boundary = previous
        }
        return lastFetchedAt < boundary
    }

    /// The current-config snapshot for widgets and menu bar text, with Codex off-device usage in its window totals.
    func tokenSnapshotIncludingOffDeviceUsage(for provider: UsageProvider) -> CostUsageTokenSnapshot? {
        let snapshot = self.tokenSnapshotForCurrentProviderConfig(for: provider)?.snapshot
        // Provider-specific by design: only Codex has account-wide daily totals that include cloud sessions.
        return provider == .codex ? self.codexSnapshotIncludingOffDeviceUsage(snapshot) : snapshot
    }

    func codexSnapshotIncludingOffDeviceUsage(_ snapshot: CostUsageTokenSnapshot?) -> CostUsageTokenSnapshot? {
        guard let snapshot, let account = self.codexAccountDailyTokens,
              let usage = CodexOffDeviceUsage.estimate(
                  account: account,
                  local: snapshot,
                  days: snapshot.historyDays,
                  now: snapshot.updatedAt,
                  calendar: self.settings.costUsageBucketCalendar)
        else { return snapshot }
        return snapshot.addingOffDeviceUsage(usage)
    }

    private func loadCodexAccountDailyTokensFromDiskIfNeeded() {
        guard !self.codexAccountUsageLoadedFromDisk else { return }
        self.codexAccountUsageLoadedFromDisk = true
        guard self.codexAccountDailyTokens == nil,
              let data = try? Data(contentsOf: Self.codexAccountDailyTokensURL()),
              let stored = try? JSONDecoder().decode(CodexAccountDailyTokens.self, from: data)
        else { return }
        self.codexAccountDailyTokens = stored
    }

    private nonisolated static func saveCodexAccountDailyTokens(_ value: CodexAccountDailyTokens) {
        let url = self.codexAccountDailyTokensURL()
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    nonisolated static func codexAccountDailyTokensURL() -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return root
            .appendingPathComponent("CodexBar", isDirectory: true)
            .appendingPathComponent("codex-account-daily-tokens.json", isDirectory: false)
    }
}
