import Foundation
import IssaCore

/// Multi-book retrieval over an `AskScope` (earlier finished volumes plus the
/// current book up to the reader's boundary).
///
/// Composes the existing per-book `AskIndexStore`, `AskRetriever`, and
/// `SemanticRetriever` primitives with no merged database and no schema changes:
/// - One series-wide spoiler guard (`unmetWords`) so earlier-book characters
///   are answered while unread current-book characters are still refused.
/// - Earlier volumes structurally force paratext & preview filtering ON.
/// - Pooled ranking via `SemanticRetriever.selectPooledSpans` with a 40% floor
///   for the current book when it mentions the asked names.
/// - Graceful mixed mode: embedded volumes use pooled semantic + rank-interleaved
///   FTS RRF while unembedded earlier volumes contribute disjoint FTS slots.
public struct SeriesRetriever: Sendable {
    public enum Limits {
        /// Share of the excerpt limit reserved for the book currently being read
        /// when that book has matching evidence, keeping present-tense state
        /// questions ("who is king now?") anchored while letting earlier books
        /// take the full budget for earlier-only characters.
        public static let currentBookFloorShare = 0.40
    }

    private let store: AskIndexStore
    private let scope: AskScope
    private let recencyPassages: Int
    private let reservesCurrentFloor: Bool

    public init(
        store: AskIndexStore,
        scope: AskScope,
        recencyPassages: Int = AskRetriever.Limits.recencyPassages,
        reservesCurrentFloor: Bool = true,
    ) {
        self.store = store
        self.scope = scope
        self.recencyPassages = recencyPassages
        self.reservesCurrentFloor = reservesCurrentFloor
    }

    /// Runs series-wide guard, recap/ending routing, and pooled retrieval
    /// (semantic + FTS when ready, FTS otherwise).
    public func retrieveWithSemantic(
        question: String,
        limit: Int = AskRetriever.Limits.excerpts,
        embedder: (any EmbeddingModel)? = nil,
        semanticOptions: AskProfile.SemanticOptions? = nil,
    ) async throws -> (retrieval: AskRetriever.Retrieval, usedSemantic: Bool) {
        let known = (try? await store.topNames(
            in: scope, limit: AskRetriever.Limits.knownNames,
        )) ?? []
        let bookNames = try await store.nameWords(in: scope)
        let terms = QueryTerms.extract(from: question, knownNames: known, bookNames: bookNames)

        // Single pass per volume: establishes both the series-wide spoiler guard
        // (using full `nameCandidates`) and which volumes contain an asked
        // proper name (ignoring common words pulled from the multi-book name union).
        var remainingUnmet = terms.nameCandidates
        let properTokens = Set(terms.names.flatMap { QueryTerms.tokens(in: $0).map(QueryTerms.strippingPossessive) })
        let routingNames = terms.nameCandidates.filter { properTokens.contains($0) }
        let routingSet = Set(routingNames.isEmpty ? terms.nameCandidates : routingNames)
        var matchingVolumes: Set<String> = []
        if terms.nameCandidates.isEmpty {
            matchingVolumes = Set(scope.volumes.map(\.bookUUID))
        } else {
            for volume in scope.volumes {
                let volUnmet = try await store.unmetWords(
                    terms.nameCandidates,
                    in: volume.bookUUID,
                    before: volume.boundary,
                    skipsParatext: volume.skipsParatextOverride,
                    extraHiddenSpines: volume.extraHiddenSpines,
                )
                let volUnmetSet = Set(volUnmet)
                if routingSet.contains(where: { !volUnmetSet.contains($0) }) {
                    matchingVolumes.insert(volume.bookUUID)
                }
                if !remainingUnmet.isEmpty {
                    remainingUnmet = remainingUnmet.filter { volUnmetSet.contains($0) }
                }
            }
        }
        guard remainingUnmet.isEmpty else { return (.notYet(unmet: remainingUnmet), false) }

        // "How did the previous book end?" / "How did book 4 wrap up?" — route
        // to Book N-1's trailing story chapter when Book N-1 is in scope; if
        // Book N-1 is missing, return `.notYet` rather than falling through to
        // Book N's recap or substituting Book N-2.
        let previousNumber = scope.current.bookNumber.map { $0 - 1 }
        if !terms.names.contains(where: { !QueryTerms.stopWords.contains($0.lowercased()) }),
           Self.asksAboutPreviousBook(question, previousNumber: previousNumber) {
            if let previousNumber,
               let previous = scope.earlier.last,
               previous.bookNumber == previousNumber {
                let tail = try await store.lastStoryRecapPassages(
                    in: previous.bookUUID, limit: max(limit, 60),
                    skipsParatext: previous.skipsParatextOverride,
                    extraHiddenSpines: previous.extraHiddenSpines,
                    package: previous.source.package,
                )
                if !tail.isEmpty {
                    return (.evidence(AskRetriever.recapRanked(tail), kind: .recap), false)
                }
            }
            return (.notYet(unmet: []), false)
        }

        // Generic recap ("What has happened so far?") stays strictly on the
        // current book so earlier volumes never bury the reader's chapter.
        if terms.isRecap, !AskRetriever.namesATopic(terms) {
            let recap = try await store.recapPassages(
                in: scope.current.bookUUID, before: scope.current.boundary,
                limit: limit, skipsParatext: scope.current.skipsParatextOverride,
            )
            guard !recap.isEmpty else { return (.notYet(unmet: []), false) }
            return (.evidence(AskRetriever.recapRanked(recap), kind: .recap), false)
        }

        let currentHasAskedNames = matchingVolumes.contains(scope.current.bookUUID)

        if let embedder, let semanticOptions {
            let targetLimit = semanticOptions.excerptLimit ?? limit
            let semanticFloor = currentFloor(for: targetLimit, currentHasAskedNames: currentHasAskedNames)
            do {
                if let semantic = try await retrieveSemanticMixed(
                    sanitisedQuestion: QueryTerms.sanitise(question),
                    terms: terms,
                    matchingVolumes: matchingVolumes,
                    embedder: embedder,
                    options: semanticOptions,
                    targetLimit: targetLimit,
                    currentFloor: semanticFloor,
                ), !semantic.isEmpty {
                    let pinned = try await pinningSubjectBoundaryPassages(for: terms, into: semantic)
                    return (.evidence(pinned, kind: terms.kind), true)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                IssaLog.info("ask series semantic fell back", [
                    "kind": String(describing: type(of: error)),
                ])
            }
        }

        let ftsFloor = currentFloor(for: limit, currentHasAskedNames: currentHasAskedNames)
        let fts = try await retrieveFTS(
            terms: terms,
            matchingVolumes: matchingVolumes,
            limit: limit,
            currentFloor: ftsFloor,
            currentHasAskedNames: currentHasAskedNames,
        )
        guard !fts.isEmpty else { return (.notYet(unmet: []), false) }
        let pinned = try await pinningSubjectBoundaryPassages(for: terms, into: fts)
        return (.evidence(pinned, kind: terms.kind), false)
    }

    private func currentFloor(for limit: Int, currentHasAskedNames: Bool) -> Int {
        guard reservesCurrentFloor, currentHasAskedNames, limit > 0 else { return 0 }
        return min(limit, max(1, Int((Double(limit) * Limits.currentBookFloorShare).rounded())))
    }

    // MARK: - Mixed Semantic + FTS

    private func retrieveSemanticMixed(
        sanitisedQuestion: String,
        terms: QueryTerms,
        matchingVolumes: Set<String>,
        embedder: any EmbeddingModel,
        options: AskProfile.SemanticOptions,
        targetLimit: Int,
        currentFloor: Int,
    ) async throws -> [PassageRanker.Ranked]? {
        var readyVolumes: [(index: Int, volume: AskScope.Volume)] = []
        var unembeddedEarlier: [(index: Int, volume: AskScope.Volume)] = []

        for (index, volume) in scope.volumes.enumerated() {
            let isCurrent = volume.bookUUID == scope.current.bookUUID
            let upTo: Int? = isCurrent ? volume.boundary.spineIndex : nil
            let progress = try await store.embeddingProgress(
                in: volume.bookUUID,
                modelID: embedder.modelID,
                upToSpine: upTo,
                ensureSpans: isCurrent,
                skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )
            let missing = max(0, progress.total - progress.embedded)
            if isCurrent {
                guard progress.total > 0, missing <= SemanticRetriever.Limits.inlineEmbeddingCap else {
                    return nil
                }
                if missing > 0 {
                    _ = try await store.ensureEmbeddings(
                        in: volume.bookUUID,
                        embedder: embedder,
                        upToSpine: volume.boundary.spineIndex,
                        batchSize: SemanticRetriever.Limits.indexingBatchSize,
                    )
                }
                readyVolumes.append((index, volume))
            } else if progress.total > 0, missing == 0 {
                readyVolumes.append((index, volume))
            } else {
                unembeddedEarlier.append((index, volume))
            }
        }
        try Task.checkCancellation()

        // Reserve disjoint FTS slots for any earlier volumes not yet embedded.
        // When an embedded volume matches (e.g. current book during `searchBook`
        // with `currentFloor == 0`), cap unembedded earlier FTS at half of the
        // non-floor budget so the embedded current book is never starved.
        let anyReadyMatches = readyVolumes.contains { matchingVolumes.contains($0.volume.bookUUID) }
        var unembeddedFTS: [PassageRanker.Ranked] = []
        if !unembeddedEarlier.isEmpty {
            let maxUnembedded = anyReadyMatches
                ? max(1, (targetLimit - currentFloor) / 2)
                : targetLimit
            if maxUnembedded > 0 {
                let lists = try await ftsEvidence(
                    for: terms,
                    volumes: unembeddedEarlier.map(\.volume),
                    matchingVolumes: matchingVolumes,
                    limit: maxUnembedded,
                )
                unembeddedFTS = Self.interleave(lists, limit: maxUnembedded)
            }
        }

        // If asked names only appear in unembedded earlier volumes (e.g. day-one
        // current-only embeddings asking about an earlier-only character), return
        // the unembedded FTS evidence directly without padding unrelated dense hits.
        if !anyReadyMatches, !unembeddedFTS.isEmpty {
            return chronological(renumbered(unembeddedFTS))
        }

        let semanticBudget = max(0, targetLimit - unembeddedFTS.count)
        if semanticBudget == 0 {
            return unembeddedFTS.isEmpty ? nil : chronological(renumbered(unembeddedFTS))
        }

        guard let queryVector = try await embedder.embed([sanitisedQuestion], mode: .query).first,
              !queryVector.isEmpty
        else { return nil }

        let ftsPattern = FTSQuery.any(terms.searchTokens)
        var pooledSpans: [(volumeIndex: Int, span: EmbeddedSpan)] = []
        var ftsHitsByVolume: [(volumeIndex: Int, hits: [RetrievedPassage])] = []
        let currentIndex = scope.earlier.count

        // Newest volume first for FTS tie-breaking in rank-interleaving.
        for (index, volume) in readyVolumes.reversed() {
            let spans = try await store.embeddedSpans(
                in: volume.bookUUID,
                modelID: embedder.modelID,
                before: volume.boundary,
                skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )
            for span in spans { pooledSpans.append((index, span)) }

            if let ftsPattern, matchingVolumes.contains(volume.bookUUID) {
                let hits = try await store.passages(
                    matching: ftsPattern,
                    in: volume.bookUUID,
                    before: volume.boundary,
                    order: .relevance,
                    limit: SemanticRetriever.Limits.ftsCandidatePool,
                    skipsParatext: volume.skipsParatextOverride,
                    extraHiddenSpines: volume.extraHiddenSpines,
                )
                if !hits.isEmpty {
                    ftsHitsByVolume.append((index, hits))
                }
            }
        }
        guard !pooledSpans.isEmpty else { return nil }

        let selected = SemanticRetriever.selectPooledSpans(
            queryVector: queryVector,
            admittedSpans: pooledSpans,
            ftsHitsByVolume: ftsHitsByVolume,
            currentVolumeIndex: currentIndex,
            currentBoundary: scope.current.boundary,
            limit: semanticBudget,
            currentFloor: min(currentFloor, semanticBudget),
            neighbourRadius: options.neighbourRadius,
            neighbourTopK: min(SemanticRetriever.Limits.neighbourTopK, semanticBudget),
            recencySpans: recencyPassages > 0 ? options.recencySpans : 0,
            rrfK: SemanticRetriever.Limits.rrfK,
        )

        var byVolume: [Int: [(span: EmbeddedSpan, priority: Int)]] = [:]
        for item in selected {
            byVolume[item.volumeIndex, default: []].append((item.span, item.priority))
        }
        var reconstructed: [PassageRanker.Ranked] = []
        for (index, spans) in byVolume {
            let volume = scope.volumes[index]
            let built = try await store.reconstructSpans(
                spans, in: volume.bookUUID, before: volume.boundary,
                skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )
            reconstructed.append(contentsOf: built)
        }

        guard !unembeddedFTS.isEmpty else { return chronological(reconstructed) }
        return chronological(Self.blendSemantic(reconstructed, withUnembeddedFTS: unembeddedFTS))
    }

    /// Merges reconstructed semantic spans with disjoint unembedded-FTS hits
    /// without priority collisions: top semantic hit (0), immediate recency (1),
    /// and older recency (10_000+) keep their slots; remaining semantic hits and
    /// unembedded FTS hits interleave cleanly from priority 2 upward.
    static func blendSemantic(
        _ semantic: [PassageRanker.Ranked],
        withUnembeddedFTS fts: [PassageRanker.Ranked],
    ) -> [PassageRanker.Ranked] {
        var pinned: [PassageRanker.Ranked] = []
        var middleSemantic: [PassageRanker.Ranked] = []
        var trailingRecency: [PassageRanker.Ranked] = []
        for item in semantic {
            if item.priority <= 1 {
                pinned.append(item)
            } else if item.priority >= 10_000 {
                trailingRecency.append(item)
            } else {
                middleSemantic.append(item)
            }
        }
        middleSemantic.sort { $0.priority < $1.priority }
        let interleaved = interleave([middleSemantic, fts], limit: middleSemantic.count + fts.count)
            .enumerated()
            .map { idx, item in PassageRanker.Ranked(retrieved: item.retrieved, priority: 2 + idx) }
        return pinned + interleaved + trailingRecency
    }

    // MARK: - FTS Fallback

    private func retrieveFTS(
        terms: QueryTerms,
        matchingVolumes: Set<String>,
        limit: Int,
        currentFloor: Int,
        currentHasAskedNames: Bool,
    ) async throws -> [PassageRanker.Ranked] {
        var currentRanked: [PassageRanker.Ranked] = []
        if currentHasAskedNames || terms.kind.subject == nil {
            let currentRetriever = AskRetriever(
                store: store, bookUUID: scope.current.bookUUID,
                boundary: scope.current.boundary, allowsFastPath: false,
                recencyPassages: 0, skipsParatext: scope.current.skipsParatextOverride,
            )
            let found = try await currentRetriever.evidenceForSeries(for: terms, limit: limit)
            currentRanked = EvidenceFinder.ranked(found).sorted { $0.priority < $1.priority }
        }

        let earlierLists = try await ftsEvidence(
            for: terms,
            volumes: scope.earlier,
            matchingVolumes: matchingVolumes,
            limit: limit,
        )

        let picked: [PassageRanker.Ranked]
        if currentFloor == 0 {
            // Without a reserved floor (e.g. `searchBook` tool), rank-interleave
            // the current book alongside earlier volumes so earlier hits never
            // starve current-book results.
            let allLists = currentRanked.isEmpty ? earlierLists : ([currentRanked] + earlierLists)
            picked = Self.interleave(allLists, limit: limit)
        } else {
            let earlierMerged = Self.interleave(earlierLists, limit: limit)
            let safeFloor = min(currentFloor, limit)
            let currentCap = min(currentRanked.count, max(safeFloor, limit - earlierMerged.count))
            let earlierCap = max(0, min(earlierMerged.count, limit - currentCap))
            var merged: [PassageRanker.Ranked] = []
            merged.reserveCapacity(currentCap + earlierCap)
            var ci = 0
            var ei = 0
            while ci < currentCap || ei < earlierCap {
                if ci < currentCap {
                    merged.append(currentRanked[ci])
                    ci += 1
                }
                if ei < earlierCap {
                    merged.append(earlierMerged[ei])
                    ei += 1
                }
            }
            picked = merged
        }

        var result = renumbered(picked)
        if recencyPassages > 0 {
            let recent = try await store.recapPassages(
                in: scope.current.bookUUID, before: scope.current.boundary,
                limit: recencyPassages, skipsParatext: scope.current.skipsParatextOverride,
            )
            let chapterRecent = AskRetriever.inReadersChapter(recent, boundary: scope.current.boundary)
            let offset = (result.map(\.priority).max() ?? -1) + 1
            let extra = AskRetriever.recapRanked(chapterRecent).filter { candidate in
                !result.contains {
                    $0.passage.bookUUID == candidate.passage.bookUUID
                        && $0.passage.spineIndex == candidate.passage.spineIndex
                        && $0.passage.start < candidate.passage.end
                        && candidate.passage.start < $0.passage.end
                }
            }.map { PassageRanker.Ranked(retrieved: $0.retrieved, priority: $0.priority + offset) }
            result.append(contentsOf: extra)
        }

        return chronological(result)
    }

    private func ftsEvidence(
        for terms: QueryTerms,
        volumes: [AskScope.Volume],
        matchingVolumes: Set<String>,
        limit: Int,
    ) async throws -> [[PassageRanker.Ranked]] {
        var lists: [[PassageRanker.Ranked]] = []
        // Newest earlier book first so ties in rank-interleaving favour the
        // most recent earlier state.
        for volume in volumes.reversed() {
            guard matchingVolumes.contains(volume.bookUUID) else { continue }
            let retriever = AskRetriever(
                store: store, bookUUID: volume.bookUUID,
                boundary: volume.boundary, allowsFastPath: false,
                recencyPassages: 0, skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )
            let found = try await retriever.evidenceForSeries(for: terms, limit: limit)
            if !found.isEmpty {
                lists.append(EvidenceFinder.ranked(found).sorted { $0.priority < $1.priority })
            }
        }
        return lists
    }

    private func renumbered(_ items: [PassageRanker.Ranked]) -> [PassageRanker.Ranked] {
        items.enumerated().map { idx, item in
            PassageRanker.Ranked(retrieved: item.retrieved, priority: idx)
        }
    }

    private static func interleave(
        _ lists: [[PassageRanker.Ranked]], limit: Int,
    ) -> [PassageRanker.Ranked] {
        guard !lists.isEmpty, limit > 0 else { return [] }
        var result: [PassageRanker.Ranked] = []
        var depth = 0
        while result.count < limit {
            var addedAny = false
            for list in lists where depth < list.count {
                result.append(list[depth])
                addedAny = true
                if result.count >= limit { break }
            }
            if !addedAny { break }
            depth += 1
        }
        return result
    }

    /// Pins at most two bounded subject-boundary mentions at top priority:
    /// - `.identity` ("Who is X?"): earliest two already-read mentions across the series,
    ///   matching single-book `AskRetriever.mergingIdentityIntros`.
    /// - Named recaps ("What happened to X so far?"): newest two already-read mentions
    ///   across the series so brief late-book status updates are never crowded out by
    ///   denser earlier scenes.
    private func pinningSubjectBoundaryPassages(
        for terms: QueryTerms,
        into base: [PassageRanker.Ranked],
    ) async throws -> [PassageRanker.Ranked] {
        guard reservesCurrentFloor, !base.isEmpty else { return base }

        let tokens: [String]
        let order: PassageOrder
        let volumes: [AskScope.Volume]
        if case let .identity(subject) = terms.kind {
            tokens = subject.tokens
            order = .bookOrder
            volumes = scope.volumes
        } else if terms.isRecap, AskRetriever.namesATopic(terms) {
            var seen = Set<String>()
            tokens = terms.names
                .flatMap { QueryTerms.tokens(in: $0).map(QueryTerms.strippingPossessive) }
                .filter {
                    $0.count > 1
                        && !QueryTerms.stopWords.contains($0)
                        && !AskRetriever.genericRecapWords.contains($0)
                        && seen.insert($0).inserted
                }
            guard !tokens.isEmpty, tokens.count <= 3 else { return base }
            order = .newestFirst
            volumes = Array(scope.volumes.reversed())
        } else {
            return base
        }

        var pinned = try await boundaryHits(matching: tokens, in: volumes, order: order, limit: 2)
        // For multi-word named recaps (e.g. "Charles Friedman"), late-book updates often
        // use only the surname ("Mr. Friedman"). Keep 1 newest surname hit alongside the
        // newest full-name hit so neither crowds out the other.
        if order == .newestFirst, tokens.count > 1, let head = tokens.last,
           let headHit = try await boundaryHits(matching: [head], in: volumes, order: .newestFirst, limit: 1).first,
           !pinned.contains(where: { $0.passage.isCovered(by: [headHit.passage]) || headHit.passage.isCovered(by: [$0.passage]) }) {
            pinned = [headHit] + Array(pinned.prefix(1))
        }
        guard !pinned.isEmpty else { return base }

        let existing = base.map(\.passage)
        var combined = base
        for hit in pinned where !hit.passage.isCovered(by: existing) {
            combined.append(PassageRanker.Ranked(retrieved: hit, priority: 0))
        }
        return combined.count == base.count ? base : chronological(combined)
    }

    private func boundaryHits(
        matching tokens: [String],
        in volumes: [AskScope.Volume],
        order: PassageOrder,
        limit: Int,
    ) async throws -> [RetrievedPassage] {
        guard let pattern = FTSQuery.all(tokens), limit > 0 else { return [] }
        var hits: [RetrievedPassage] = []
        for volume in volumes {
            let remaining = limit - hits.count
            guard remaining > 0 else { break }
            let found = try await store.passages(
                matching: pattern, in: volume.bookUUID, before: volume.boundary,
                order: order, limit: remaining,
                skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )
            hits.append(contentsOf: found)
        }
        return hits
    }

    private func chronological(_ items: [PassageRanker.Ranked]) -> [PassageRanker.Ranked] {
        items.sorted { left, right in
            let a = left.passage
            let b = right.passage
            return (scope.volumeOrder(for: a.bookUUID), a.spineIndex, a.start, a.ordinal)
                < (scope.volumeOrder(for: b.bookUUID), b.spineIndex, b.start, b.ordinal)
        }
    }

    private static let previousBookCues: Set<String> = [
        "end", "ended", "ending", "happened", "recap", "summary", "summarize", "summarise", "wrap", "wrapped",
    ]

    /// Detects un-named questions specifically asking for the previous book's
    /// ending or recap ("How did the previous book end?", "How did book 4 wrap up?").
    /// Matches whole tokens so words like "friend" or "defend" never trigger false positives.
    static func asksAboutPreviousBook(_ question: String, previousNumber: Int? = nil) -> Bool {
        let lower = question.lowercased()
        var referencesPrevious = lower.contains("previous book")
            || lower.contains("last book")
            || lower.contains("prior book")
            || lower.contains("book before")
        if !referencesPrevious, let previousNumber, previousNumber >= 1 {
            referencesPrevious = lower.range(
                of: #"\bbook\s+\#(previousNumber)\b"#, options: .regularExpression,
            ) != nil
        }
        guard referencesPrevious else { return false }
        let tokens = Set(QueryTerms.tokens(in: question))
        return !tokens.isDisjoint(with: previousBookCues)
    }
}
