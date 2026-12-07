import Foundation

extension CostUsageStore {
    struct StoredFileDetails: Codable {
        var lastTotals: CostUsageCodexTotals?
        var projectPath: String?
        var canonicalProjectPath: String?
        var costCacheComplete: Bool?
        var session: CostUsageCodexSessionMetadata?
        var workspaceFingerprint: String?
        var hasRows: Bool
        var hasTurnIDs: Bool
        var hasTokenSnapshots: Bool
        var hasSeenRawTotals: Bool
        var divergentTotals: Bool?
        var interleavedTotals: Bool?
        var parserRevision: Int?
        var hasExactUsageRowIndex: Bool?
        var forkAccountingState: CostUsageScanner.CodexForkAccountingState?
        var requestLedgerState: CostUsageScanner.CodexRequestLedgerState?

        enum CodingKeys: String, CodingKey {
            case lastTotals
            case projectPath
            case canonicalProjectPath
            case costCacheComplete
            case session
            case workspaceFingerprint
            case hasRows
            case hasTurnIDs
            case hasTokenSnapshots
            case hasSeenRawTotals
            case divergentTotals
            case interleavedTotals
            case parserRevision
            case hasExactUsageRowIndex
            case forkAccountingState
            case requestLedgerState
        }
    }

    /// How much of the persisted request ledger a details decode materializes. The scanner needs all of it, while
    /// read views only project turn performance (reports) or nothing (status, activity, session details).
    /// `mirroredResponses` can be most of the persisted bytes on large corpora, and decoding it for every read view
    /// pushed Codex refreshes past their deadline.
    enum CodexRequestLedgerProjection: Sendable {
        case full
        case turnPerformance
        case omitted

        static let userInfoKey = CodingUserInfoKey(rawValue: "codexRequestLedgerProjection")!

        func configured(_ decoder: JSONDecoder) -> JSONDecoder {
            decoder.userInfo[Self.userInfoKey] = self
            return decoder
        }
    }

    fileprivate struct StoredTurnPerformanceLedger: Decodable {
        var turnPerformance: [String: CostUsageScanner.CodexTurnPerformanceState]?
    }
}

extension CostUsageStore.StoredFileDetails {
    /// Mirrors the synthesized decoding, except that the request ledger honors the decoder's
    /// `CodexRequestLedgerProjection`. Encoding stays synthesized, so persisted payloads are unchanged.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.lastTotals = try container.decodeIfPresent(CostUsageCodexTotals.self, forKey: .lastTotals)
        self.projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath)
        self.canonicalProjectPath = try container.decodeIfPresent(String.self, forKey: .canonicalProjectPath)
        self.costCacheComplete = try container.decodeIfPresent(Bool.self, forKey: .costCacheComplete)
        self.session = try container.decodeIfPresent(CostUsageCodexSessionMetadata.self, forKey: .session)
        self.workspaceFingerprint = try container.decodeIfPresent(String.self, forKey: .workspaceFingerprint)
        self.hasRows = try container.decode(Bool.self, forKey: .hasRows)
        self.hasTurnIDs = try container.decode(Bool.self, forKey: .hasTurnIDs)
        self.hasTokenSnapshots = try container.decode(Bool.self, forKey: .hasTokenSnapshots)
        self.hasSeenRawTotals = try container.decode(Bool.self, forKey: .hasSeenRawTotals)
        self.divergentTotals = try container.decodeIfPresent(Bool.self, forKey: .divergentTotals)
        self.interleavedTotals = try container.decodeIfPresent(Bool.self, forKey: .interleavedTotals)
        self.parserRevision = try container.decodeIfPresent(Int.self, forKey: .parserRevision)
        self.hasExactUsageRowIndex = try container.decodeIfPresent(Bool.self, forKey: .hasExactUsageRowIndex)
        self.forkAccountingState = try container.decodeIfPresent(
            CostUsageScanner.CodexForkAccountingState.self,
            forKey: .forkAccountingState)
        let projection = decoder.userInfo[CostUsageStore.CodexRequestLedgerProjection.userInfoKey]
            as? CostUsageStore.CodexRequestLedgerProjection ?? .full
        switch projection {
        case .full:
            self.requestLedgerState = try container.decodeIfPresent(
                CostUsageScanner.CodexRequestLedgerState.self,
                forKey: .requestLedgerState)
        case .turnPerformance:
            self.requestLedgerState = try container.decodeIfPresent(
                CostUsageStore.StoredTurnPerformanceLedger.self,
                forKey: .requestLedgerState)
                .map { stored in
                    var ledger = CostUsageScanner.CodexRequestLedgerState()
                    ledger.turnPerformance = stored.turnPerformance
                    return ledger
                }
        case .omitted:
            self.requestLedgerState = nil
        }
    }
}
