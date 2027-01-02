import Foundation
import ProcessorCore

extension SettingsAnswers {
    /// A whole-batch accuracy estimate needs evidence for every public stratum with pages in the batch.
    func publicReadingScores(for route: SettingsRouteTable.Route) -> [(score: Double, share: Double)]? {
        var scores: [(Double, Double)] = []
        for (stratum, share) in strata.sorted(by: { $0.key < $1.key }) where share > 0 {
            guard let score = route.publicStrict(stratum) else { return nil }
            scores.append((score, share))
        }
        return scores
    }
}

extension SettingsSolver {
    static let routedKinds: [PageKindName] = [.typewritten, .printed, .handwritten]

    struct ReadingPlan {
        let fallback: Cand
        let byKind: [PageKindName: Cand]
        let accuracy: Double?
        let hours: Double
        let usd: Double
        let weeklyPoints: Double

        /// Only for comparing direct Gemini plans with each other. This score was measured at Low effort.
        var lowEffortBaseline: Double?
        /// Highest accuracy absorbed when pruning a slower/costlier plan within `readingFloor`,
        /// carried into `bestByAccuracyWithTieBreak` so chained ties cannot drift past `readingFloor`.
        var frontierAnchorScore: Double? = nil

        var accuracyForRanking: Double { accuracy ?? -.infinity }

        var id: String {
            ([fallback.id] + SettingsSolver.routedKinds.map { byKind[$0]?.id ?? "" }).joined(separator: "|")
        }

        func fits(_ limits: SolveState) -> Bool {
            hours <= limits.hours + 1e-9 && usd <= limits.ceiling + 1e-9
                && weeklyPoints <= limits.weeklyPlanLimit + 1e-9
        }
    }

    /// Each group shares a connection the runtime can use for the entire batch. Costs are accumulated by
    /// page share before timing the workflow once, so its per-document and output work is never counted twice.
    func readingPlans(readers: [Cand], defaults: [Cand], defaultShare: Double, routeByKind: Bool = true,
                      unmeasuredFallbackIDs: Set<String> = [],
                      hours: (Cand, Double, Double) -> Double) -> [ReadingPlan] {
        let mix = answers.mix.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        let strata = answers.strata.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        let total = mix.reduce(0) { $0 + $1.value } + strata.reduce(0) { $0 + $1.value }
        let classified = total > 0 ? (1 - min(1, max(0, defaultShare))) / total : 0
        func score(_ c: Cand, kind: String) -> Double? {
            let key = kind == "handwritten" ? "hands16" : kind
            return c.route.strict(key) ?? c.route.figure(key)
        }
        let kinds = routeByKind ? Self.routedKinds.filter { classified * (answers.mix[$0.rawValue] ?? 0) > 0 } : []
        let parts = kinds.map { kind in
            (kind, classified * (answers.mix[kind.rawValue] ?? 0))
        }
        let fallbackWeight = max(0, 1 - parts.reduce(0) { $0 + $1.1 })
        let extraMix = mix.filter { key, _ in !kinds.contains { $0.rawValue == key } }
        let usable = readers.filter { $0.blockers.isEmpty }
        var plans: [ReadingPlan] = []
        for fallback in defaults where fallback.blockers.isEmpty {
            let fallbackScore = fallback.route.strict("overall") ?? fallback.route.figure("overall") ?? fallback.value
            let publicScores = answers.publicReadingScores(for: fallback.route)
            // The fallback sets the run's thinking level, including for its page-kind readers.
            let hasMeasuredAccuracy = publicScores != nil && !unmeasuredFallbackIDs.contains(fallback.id)
            var baseAccuracy = fallbackScore * fallbackWeight
            for (kind, share) in extraMix {
                baseAccuracy += ((score(fallback, kind: kind) ?? fallbackScore) - fallbackScore) * share * classified
            }
            for (score, share) in publicScores ?? [] {
                baseAccuracy += (score - fallbackScore) * share * classified
            }
            let options = usable.contains(where: { $0.id == fallback.id }) ? usable : usable + [fallback]
            func visit(_ index: Int, byKind: [PageKindName: Cand], accuracy: Double, readHours: Double,
                       visionShare: Double, usd: Double, weekly: Double) {
                guard index < parts.count else {
                    plans.append(ReadingPlan(fallback: fallback, byKind: byKind,
                                             accuracy: hasMeasuredAccuracy ? accuracy : nil,
                                             hours: hours(fallback, readHours, visionShare), usd: usd, weeklyPoints: weekly,
                                             lowEffortBaseline: !hasMeasuredAccuracy && publicScores != nil ? accuracy : nil))
                    return
                }
                let (kind, share) = parts[index]
                for c in options {
                    let measured = score(c, kind: kind.rawValue)
                    guard let value = measured ?? (c.id == fallback.id ? fallbackScore : nil) else { continue }
                    let vision = c.id == "apple-vision"
                    var choices = byKind
                    choices[kind] = c
                    visit(index + 1, byKind: choices, accuracy: accuracy + value * share,
                          readHours: readHours + (vision ? 0 : c.hours * share),
                          visionShare: visionShare + (vision ? share : 0),
                          usd: usd + c.usd * share, weekly: weekly + c.weeklyPoints * share)
                }
            }
            let vision = fallback.id == "apple-vision"
            visit(0, byKind: [:], accuracy: baseAccuracy, readHours: vision ? 0 : fallback.hours * fallbackWeight,
                  visionShare: vision ? fallbackWeight : 0, usd: fallback.usd * fallbackWeight,
                  weekly: fallback.weeklyPoints * fallbackWeight)
        }
        return plans
    }

    /// A frontier point cannot improve time or cost without giving up accuracy beyond `readingFloor` or another resource.
    static func readingFrontier(_ plans: [ReadingPlan], compareGeminiBaselines: Bool = false) -> [ReadingPlan] {
        func comparisonScore(_ plan: ReadingPlan) -> Double {
            if compareGeminiBaselines, let baseline = plan.lowEffortBaseline { return baseline }
            return plan.accuracyForRanking
        }
        func noWorseResources(_ a: ReadingPlan, than b: ReadingPlan) -> Bool {
            a.hours <= b.hours + 1e-9 && a.usd <= b.usd + 1e-9 && a.weeklyPoints <= b.weeklyPoints + 1e-9
        }
        let ordered = plans.sorted {
            let lhs = (-comparisonScore($0), $0.hours, $0.usd, $0.weeklyPoints, $0.byKind.isEmpty ? 0 : 1, -$0.fallback.value)
            let rhs = (-comparisonScore($1), $1.hours, $1.usd, $1.weeklyPoints, $1.byKind.isEmpty ? 0 : 1, -$1.fallback.value)
            if lhs != rhs { return lhs < rhs }
            return $0.id < $1.id
        }
        var frontier: [(plan: ReadingPlan, anchorScore: Double)] = []
        for plan in ordered {
            if frontier.contains(where: { noWorseResources($0.plan, than: plan) }) { continue }
            let score = comparisonScore(plan)
            // Prune slower/costlier frontier entries whose accuracy advantage is within `readingFloor`,
            // anchoring on the highest score absorbed so chained pruning never drifts past `readingFloor`.
            var absorbedAnchor = score
            frontier.removeAll { entry in
                guard noWorseResources(plan, than: entry.plan),
                      score >= entry.anchorScore - Self.readingFloor - 1e-9 else { return false }
                absorbedAnchor = max(absorbedAnchor, entry.anchorScore)
                return true
            }
            var keptPlan = plan
            if absorbedAnchor > score + 1e-9 {
                keptPlan.frontierAnchorScore = absorbedAnchor
            }
            frontier.append((plan: keptPlan, anchorScore: absorbedAnchor))
        }
        return frontier.map(\.plan)
    }

    /// Tie-break reading plans whose accuracy sits within `readingFloor` (0.5 percentage points) by lower cost,
    /// faster time, higher raw accuracy, simpler single-reader plan, then stable id (F11: avoid false precision).
    static func bestByAccuracyWithTieBreak(_ plans: [ReadingPlan]) -> ReadingPlan? {
        guard let top = plans.map({ max($0.accuracyForRanking, $0.frontierAnchorScore ?? -.infinity) }).max() else {
            return nil
        }
        guard top.isFinite else { return plans.first }
        let tied = plans.filter { $0.accuracyForRanking >= top - Self.readingFloor - 1e-9 }
        return tied.min {
            ($0.usd, $0.hours, -$0.accuracyForRanking, $0.byKind.isEmpty ? 0 : 1, $0.id)
                < ($1.usd, $1.hours, -$1.accuracyForRanking, $1.byKind.isEmpty ? 0 : 1, $1.id)
        }
    }

    static func preferredReadingPlan(_ frontier: [ReadingPlan], preference: SettingsPreference) -> ReadingPlan? {
        guard let best = frontier.first else { return nil }
        switch preference {
        case .bestMeasured:
            return bestByAccuracyWithTieBreak(frontier) ?? best
        case .lowerCost:
            let minUSD = frontier.map(\.usd).min() ?? best.usd
            let cheapest = frontier.filter { $0.usd <= minUSD + 1e-9 }
            return bestByAccuracyWithTieBreak(cheapest) ?? best
        case .lessTime:
            // Keep the best measured accuracy achievable in the faster half of the available time range.
            let fastest = frontier.map(\.hours).min() ?? best.hours
            let midpoint = fastest + (best.hours - fastest) / 2
            let fasterHalf = frontier.filter { $0.hours <= midpoint + 1e-9 }
            return bestByAccuracyWithTieBreak(fasterHalf) ?? best
        }
    }
}
