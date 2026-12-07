import Foundation

/// A forecast together with the time it was observed. A forecast is not a reset event.
public struct CostUsageQuotaResetObservation: Sendable, Equatable {
    public let capturedAt: Date
    public let resetsAt: Date

    public init(capturedAt: Date, resetsAt: Date) {
        self.capturedAt = capturedAt
        self.resetsAt = resetsAt
    }
}

extension CostUsageTokenSnapshot {
    struct QuotaResetEvidence {
        let observations: [CostUsageQuotaResetObservation]
        /// Forecasts observed while a window was running. Until a window's first request the
        /// service floats `resetsAt` at `capturedAt + duration` on every refresh; such a value moves
        /// with the clock, so its nominal start is a refresh time rather than a quota boundary.
        let startedForecasts: [Date]
        /// Refresh times at which no window was running (the forecast floated a full duration
        /// ahead). They prove the stretch around them was idle, which is not a quota window.
        let idleCaptures: [Date]
        let resetInstants: [Date]
        let duration: TimeInterval
        let now: Date
        private let cancelledForecasts: [Date]
        private let observedRollovers: [Date]

        init(
            observations: [CostUsageQuotaResetObservation],
            resetInstants: [Date],
            duration: TimeInterval,
            now: Date)
        {
            let validObservations = observations.filter {
                $0.capturedAt.timeIntervalSince1970.isFinite && $0.resetsAt.timeIntervalSince1970.isFinite
                    && $0.capturedAt <= now && $0.resetsAt > $0.capturedAt
            }.sorted { $0.capturedAt < $1.capturedAt }
            self.observations = validObservations
            var cancelled: [Date] = []
            var rollovers: [Date] = []
            let tolerance = CostUsageTokenSnapshot.quotaWeekBoundaryTolerance
            var activeForecasts = validObservations.first.map { [$0.resetsAt] } ?? []
            for (earlier, later) in zip(validObservations, validObservations.dropFirst()) {
                guard later.capturedAt > earlier.capturedAt else { continue }
                if later.capturedAt < earlier.resetsAt,
                   abs(later.resetsAt.timeIntervalSince(earlier.resetsAt)) >= tolerance
                {
                    // Small per-refresh drift may span more than the tolerance overall.
                    // Cancel every alias of this forecast, not just its last timestamp.
                    cancelled.append(contentsOf: activeForecasts)
                    activeForecasts = [later.resetsAt]
                } else if later.capturedAt >= earlier.resetsAt {
                    if abs(later.resetsAt.addingTimeInterval(-duration).timeIntervalSince(earlier.resetsAt)) <
                        tolerance
                    {
                        rollovers.append(earlier.resetsAt)
                    }
                    activeForecasts = [later.resetsAt]
                } else {
                    activeForecasts.append(later.resetsAt)
                }
            }
            self.cancelledForecasts = cancelled.sorted()
            self.observedRollovers = rollovers.sorted()
            let classified = Self.classifyFloatingForecasts(
                validObservations,
                duration: duration,
                tolerance: tolerance)
            self.startedForecasts = classified.started
            self.idleCaptures = classified.idleCaptures
            self.resetInstants = resetInstants.filter { $0.timeIntervalSince1970.isFinite && $0 <= now }
            self.duration = duration
            self.now = now
        }

        func isCancelled(_ next: Date) -> Bool {
            let start = next.addingTimeInterval(-self.duration)
            if self.resetInstants
                .contains(where: {
                    $0 > start.addingTimeInterval(CostUsageTokenSnapshot.quotaWeekBoundaryTolerance) && $0 < next
                })
            {
                return true
            }
            return Self.containsForecast(near: next, in: self.cancelledForecasts)
        }

        func confirms(_ instant: Date) -> Bool {
            if self.resetInstants.contains(where: { $0 == instant }) {
                return true
            }
            guard instant <= self.now, !self.isCancelled(instant) else { return false }
            return Self.containsForecast(near: instant, in: self.observedRollovers)
        }

        /// A refresh captured within the tolerance of a window's first request also reports a
        /// near-full duration. It is kept as a started forecast when another refresh observed the
        /// same window running; only forecasts no running window explains count as idle.
        private static func classifyFloatingForecasts(
            _ observations: [CostUsageQuotaResetObservation],
            duration: TimeInterval,
            tolerance: TimeInterval) -> (started: [Date], idleCaptures: [Date])
        {
            guard duration > tolerance else { return (observations.map(\.resetsAt), []) }
            func floats(_ observation: CostUsageQuotaResetObservation) -> Bool {
                observation.resetsAt.timeIntervalSince(observation.capturedAt) >= duration - tolerance
            }
            let running = observations.filter { !floats($0) }.map(\.resetsAt).sorted()
            var started: [Date] = []
            var idle: [Date] = []
            for observation in observations {
                if !floats(observation) || Self.containsForecast(near: observation.resetsAt, in: running) {
                    started.append(observation.resetsAt)
                } else {
                    idle.append(observation.capturedAt)
                }
            }
            return (started, idle.sorted())
        }

        private static func containsForecast(near instant: Date, in sorted: [Date]) -> Bool {
            let tolerance = CostUsageTokenSnapshot.quotaWeekBoundaryTolerance
            let lower = instant.addingTimeInterval(-tolerance)
            var lo = 0
            var hi = sorted.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if sorted[mid] <= lower { lo = mid + 1 } else { hi = mid }
            }
            return lo < sorted.count && abs(sorted[lo].timeIntervalSince(instant)) < tolerance
        }
    }
}
