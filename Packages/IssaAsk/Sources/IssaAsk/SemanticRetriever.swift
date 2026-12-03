import Foundation
import IssaCore

/// Semantic retrieval over grouped ~175–250 word spans, blended with FTS5 BM25
/// via Reciprocal Rank Fusion (`k = 60`), bounded `±1` neighbour expansion, and
/// prioritised current-chapter recency spans.
///
/// Lives in its own pure value rather than inside `AskIndexStore` for the same
/// reason `AskRetriever` does: `AskIndexStore` is an actor that also deletes
/// index files when a download goes, so dense cosine scans and RRF fusion must
/// not sit on its executor.
public struct SemanticRetriever: Sendable {
    /// Every tuned constant for semantic span grouping, indexing, and ranking,
    /// kept together so tests assert against the shipped numbers rather than
    /// duplicating them.
    public enum Limits {
        /// Grouped span word bounds over the existing ~85-word `passage` rows.
        /// Keeps `passage` and FTS5 untouched while giving EmbeddingGemma-2 a
        /// coherent ~210-word scene unit (measured across 8 novels, 400 Qs).
        public static let spanMinWords = 175
        public static let spanMaxWords = 250
        /// Maximum unembedded read spans `AskEngine` will finish inline when a
        /// question is asked (~1–2 seconds on iPhone ANE). Beyond this (e.g., a
        /// book opened halfway through from another device), retrieval falls
        /// back immediately to upstream search rather than scoring half a book.
        public static let inlineEmbeddingCap = 16
        /// Spans committed per atomic SQLite transaction while indexing, so
        /// backgrounding or cancellation loses at most a fraction of a second.
        public static let indexingBatchSize = 8
        /// FTS5 candidate pool projected onto parent spans for RRF fusion.
        public static let ftsCandidatePool = 120
        /// Standard Reciprocal Rank Fusion smoothing constant (`1 / (k + rank)`).
        public static let rrfK: Double = 60.0
        /// Adjacent same-chapter spans pulled around top hits for narrative continuity.
        public static let neighbourRadius = 1
        /// How many top hits receive `±neighbourRadius` expansion.
        public static let neighbourTopK = 12
        /// How many trailing spans from the reader's current chapter are pinned
        /// ahead of secondary hits and neighbours so 4K budget trimming never
        /// drops the paragraph on screen.
        public static let immediateRecencySpans = 2
    }

    private let store: AskIndexStore
    private let bookUUID: String
    private let boundary: ReadingBoundary
    private let embedder: any EmbeddingModel

    public init(
        store: AskIndexStore,
        bookUUID: String,
        boundary: ReadingBoundary,
        embedder: any EmbeddingModel,
    ) {
        self.store = store
        self.bookUUID = bookUUID
        self.boundary = boundary
        self.embedder = embedder
    }

    /// Runs bounded semantic retrieval if read chapters up to `boundary.spineIndex`
    /// are embedded (or within `Limits.inlineEmbeddingCap` spans of complete,
    /// which finishes inline). Returns `nil` when more than `inlineEmbeddingCap`
    /// read spans remain unembedded so the caller falls back cleanly to upstream
    /// retrieval without ever searching a half-embedded book.
    public func retrieveIfReady(
        sanitisedQuestion: String,
        knownNames: [String],
        bookNames: Set<String>,
        options: AskProfile.SemanticOptions,
        fallbackLimit: Int,
    ) async throws -> [PassageRanker.Ranked]? {
        let progress = try await store.embeddingProgress(
            in: bookUUID,
            modelID: embedder.modelID,
            upToSpine: boundary.spineIndex,
            ensureSpans: true,
        )
        let missing = max(0, progress.total - progress.embedded)
        guard progress.total > 0 else { return nil }
        guard missing <= Limits.inlineEmbeddingCap else {
            IssaLog.info("ask semantic skipped", [
                "book": bookUUID,
                "embedded": String(progress.embedded),
                "total": String(progress.total),
                "missing": String(missing),
            ])
            return nil
        }
        let clock = ContinuousClock()
        var catchUpMs = 0
        if missing > 0 {
            let catchUpStart = clock.now
            _ = try await store.ensureEmbeddings(
                in: bookUUID,
                embedder: embedder,
                upToSpine: boundary.spineIndex,
                batchSize: Limits.indexingBatchSize,
            )
            catchUpMs = EmbeddingMath.milliseconds(since: catchUpStart, on: clock)
        }
        try Task.checkCancellation()

        let queryStart = clock.now
        guard let queryVector = try await embedder.embed([sanitisedQuestion], mode: .query).first,
              !queryVector.isEmpty
        else { return nil }
        let queryMs = EmbeddingMath.milliseconds(since: queryStart, on: clock)

        let scoreStart = clock.now
        // Read strictly bounded span vectors from SQLite, then run cosine + RRF
        // scoring here off the store actor's executor.
        let admittedSpans = try await store.embeddedSpans(
            in: bookUUID,
            modelID: embedder.modelID,
            before: boundary,
        )
        guard !admittedSpans.isEmpty else { return nil }

        let limit = options.excerptLimit ?? fallbackLimit
        var ftsHits: [RetrievedPassage] = []
        if !sanitisedQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let terms = QueryTerms.extract(
                from: sanitisedQuestion, knownNames: knownNames, bookNames: bookNames,
            )
            if let pattern = FTSQuery.any(terms.searchTokens) {
                ftsHits = try await store.passages(
                    matching: pattern,
                    in: bookUUID,
                    before: boundary,
                    order: .relevance,
                    limit: Limits.ftsCandidatePool,
                )
            }
        }

        let selected = Self.selectSpans(
            queryVector: queryVector,
            admittedSpans: admittedSpans,
            ftsHits: ftsHits,
            boundary: boundary,
            limit: limit,
            neighbourRadius: options.neighbourRadius,
            neighbourTopK: min(Limits.neighbourTopK, limit),
            recencySpans: options.recencySpans,
            rrfK: Limits.rrfK,
        )
        guard !selected.isEmpty else { return nil }

        let reconstructed = try await store.reconstructSpans(selected, in: bookUUID, before: boundary)
        IssaLog.info("ask semantic retrieval", [
            "book": bookUUID,
            "candidates": String(admittedSpans.count),
            "returned": String(reconstructed.count),
            "catchUpSpans": String(missing),
            "catchUpMs": String(catchUpMs),
            "queryMs": String(queryMs),
            "scoreMs": String(EmbeddingMath.milliseconds(since: scoreStart, on: clock)),
        ])
        return reconstructed
    }

    /// Pure ranking & selection stage (tested directly without CoreML or SQLite).
    static func selectSpans(
        queryVector: [Float],
        admittedSpans: [EmbeddedSpan],
        ftsHits: [RetrievedPassage],
        boundary: ReadingBoundary,
        limit: Int,
        neighbourRadius: Int = Limits.neighbourRadius,
        neighbourTopK: Int = Limits.neighbourTopK,
        recencySpans: Int = 3,
        rrfK: Double = Limits.rrfK,
    ) -> [(span: EmbeddedSpan, priority: Int)] {
        selectPooledSpans(
            queryVector: queryVector,
            admittedSpans: admittedSpans.map { (volumeIndex: 0, span: $0) },
            ftsHitsByVolume: ftsHits.isEmpty ? [] : [(volumeIndex: 0, hits: ftsHits)],
            currentVolumeIndex: 0,
            currentBoundary: boundary,
            limit: limit,
            currentFloor: 0,
            neighbourRadius: neighbourRadius,
            neighbourTopK: neighbourTopK,
            recencySpans: recencySpans,
            rrfK: rrfK,
        ).map { (span: $0.span, priority: $0.priority) }
    }

    /// Shared pure span selection across one or more volumes (single-book is
    /// `volumeIndex = 0, currentFloor = 0`). Per-volume FTS hit lists are
    /// rank-interleaved rather than compared by raw cross-database `bm25()`.
    static func selectPooledSpans(
        queryVector: [Float],
        admittedSpans: [(volumeIndex: Int, span: EmbeddedSpan)],
        ftsHitsByVolume: [(volumeIndex: Int, hits: [RetrievedPassage])],
        currentVolumeIndex: Int,
        currentBoundary: ReadingBoundary,
        limit: Int,
        currentFloor: Int,
        neighbourRadius: Int = Limits.neighbourRadius,
        neighbourTopK: Int = Limits.neighbourTopK,
        recencySpans: Int = 3,
        rrfK: Double = Limits.rrfK,
    ) -> [(volumeIndex: Int, span: EmbeddedSpan, priority: Int)] {
        guard !admittedSpans.isEmpty, limit > 0 else { return [] }

        struct SpanKey: Hashable {
            let volumeIndex: Int
            let spineIndex: Int
            let spanOrdinal: Int
        }

        struct SpineKey: Hashable {
            let volumeIndex: Int
            let spineIndex: Int
        }

        var scoredDense: [(volumeIndex: Int, span: EmbeddedSpan, score: Float)] = admittedSpans.map { item in
            (item.volumeIndex, item.span, EmbeddingMath.cosine(queryVector, item.span.vector))
        }
        scoredDense.sort { $0.score > $1.score }

        var ordinalRanges: [SpineKey: [(startOrdinal: Int, endOrdinal: Int, key: SpanKey)]] = [:]
        var spanByKey: [SpanKey: (volumeIndex: Int, span: EmbeddedSpan)] = [:]
        spanByKey.reserveCapacity(admittedSpans.count)
        for item in admittedSpans {
            let key = SpanKey(
                volumeIndex: item.volumeIndex,
                spineIndex: item.span.spineIndex,
                spanOrdinal: item.span.spanOrdinal,
            )
            spanByKey[key] = item
            ordinalRanges[SpineKey(volumeIndex: item.volumeIndex, spineIndex: item.span.spineIndex), default: []]
                .append((item.span.startOrdinal, item.span.endOrdinal, key))
        }

        // Rank-interleave FTS hits across volumes (preserving exact single-book
        // order when `ftsHitsByVolume.count == 1`) so cross-DB IDF skew never
        // distorts RRF ranks.
        let ordered: [(volumeIndex: Int, span: EmbeddedSpan)]
        let hasFTS = ftsHitsByVolume.contains { !$0.hits.isEmpty }
        if !hasFTS {
            ordered = scoredDense.map { ($0.volumeIndex, $0.span) }
        } else {
            var ftsRanks: [SpanKey: Int] = [:]
            var nextRank = 1
            var depth = 0
            while true {
                var anyAtDepth = false
                for group in ftsHitsByVolume where depth < group.hits.count {
                    anyAtDepth = true
                    let hit = group.hits[depth]
                    let sKey = SpineKey(volumeIndex: group.volumeIndex, spineIndex: hit.passage.spineIndex)
                    let ord = hit.passage.ordinal
                    if let ranges = ordinalRanges[sKey],
                       let match = ranges.first(where: { ord >= $0.startOrdinal && ord <= $0.endOrdinal }),
                       ftsRanks[match.key] == nil {
                        ftsRanks[match.key] = nextRank
                        nextRank += 1
                    }
                }
                if !anyAtDepth { break }
                depth += 1
            }
            if ftsRanks.isEmpty {
                ordered = scoredDense.map { ($0.volumeIndex, $0.span) }
            } else {
                var fused: [(volumeIndex: Int, span: EmbeddedSpan, score: Double)] = []
                fused.reserveCapacity(scoredDense.count)
                for (index, item) in scoredDense.enumerated() {
                    let key = SpanKey(
                        volumeIndex: item.volumeIndex,
                        spineIndex: item.span.spineIndex,
                        spanOrdinal: item.span.spanOrdinal,
                    )
                    let denseScore = 1.0 / (rrfK + Double(index + 1))
                    let ftsScore = ftsRanks[key].map { 1.0 / (rrfK + Double($0)) } ?? 0.0
                    fused.append((item.volumeIndex, item.span, denseScore + ftsScore))
                }
                fused.sort { $0.score > $1.score }
                ordered = fused.map { ($0.volumeIndex, $0.span) }
            }
        }

        // Priority layout designed for `PassageRanker.best` (which breaks ties by
        // book order, where current-chapter spans sit last):
        //   0             → top semantic hit
        //   1             → immediate current-chapter recency spans (last 2)
        //   2, 4, 6, ...  → remaining primary semantic hits
        //   3, 5, 7, ...  → ±1 neighbour spans (never crossing `boundary`, since
        //                    `spanByKey` holds only `admittedSpans`)
        //   10_000+       → earlier current-chapter recency spans
        var selectedPriorities: [SpanKey: Int] = [:]
        var rank = 0

        func addWithNeighbours(_ item: (volumeIndex: Int, span: EmbeddedSpan), cap: Int) {
            guard selectedPriorities.count < cap else { return }
            let key = SpanKey(
                volumeIndex: item.volumeIndex,
                spineIndex: item.span.spineIndex,
                spanOrdinal: item.span.spanOrdinal,
            )
            let primaryPriority = rank == 0 ? 0 : (rank * 2)
            let neighbourPriority = primaryPriority + 1 + (rank == 0 ? 2 : 0)
            let currentRank = rank
            rank += 1

            if selectedPriorities[key] == nil {
                selectedPriorities[key] = primaryPriority
            }
            if currentRank < neighbourTopK, neighbourRadius > 0 {
                for delta in -neighbourRadius ... neighbourRadius where delta != 0 {
                    guard selectedPriorities.count < cap else { break }
                    let nKey = SpanKey(
                        volumeIndex: item.volumeIndex,
                        spineIndex: item.span.spineIndex,
                        spanOrdinal: item.span.spanOrdinal + delta,
                    )
                    if spanByKey[nKey] != nil, selectedPriorities[nKey] == nil {
                        selectedPriorities[nKey] = neighbourPriority
                    }
                }
            }
        }

        let floor = min(max(0, currentFloor), limit)
        if floor == 0 {
            for item in ordered {
                if selectedPriorities.count >= limit { break }
                addWithNeighbours(item, cap: limit)
            }
        } else {
            // Fill global pooled ranking up to `limit - floor`, then guarantee
            // up to `floor` current-book slots, then fill any remaining room.
            // Use disjoint priority bands so promoted floor hits never tie with
            // pooled primaries (and lose chronological tie-breaks to earlier books).
            let pooledPassCap = max(0, limit - floor)
            for item in ordered {
                if selectedPriorities.count >= pooledPassCap { break }
                addWithNeighbours(item, cap: pooledPassCap)
            }
            // Shift non-top pooled priorities onto stride-4 slots (0, 4, 8, ...;
            // neighbours 5, 9, ...) so current-book floor hits can take the
            // interleaved stride-4 slots (2, 6, 10, ...) with zero collisions.
            for (key, value) in selectedPriorities where value > 0 {
                let primarySlot = (value / 2) * 4
                selectedPriorities[key] = primarySlot + (value % 2)
            }
            var currentCount = selectedPriorities.keys.filter { $0.volumeIndex == currentVolumeIndex }.count
            var floorIndex = 0
            for item in ordered where item.volumeIndex == currentVolumeIndex {
                if currentCount >= floor || selectedPriorities.count >= limit { break }
                let key = SpanKey(
                    volumeIndex: item.volumeIndex,
                    spineIndex: item.span.spineIndex,
                    spanOrdinal: item.span.spanOrdinal,
                )
                let wasPresent = selectedPriorities[key] != nil
                if !wasPresent {
                    let before = selectedPriorities.count
                    addWithNeighbours(item, cap: limit)
                    currentCount += selectedPriorities.count - before
                }
                let promotedPriority = 2 + floorIndex * 4
                if let existing = selectedPriorities[key], existing > promotedPriority {
                    selectedPriorities[key] = promotedPriority
                }
                floorIndex += 1
            }
            for item in ordered {
                if selectedPriorities.count >= limit { break }
                let key = SpanKey(
                    volumeIndex: item.volumeIndex,
                    spineIndex: item.span.spineIndex,
                    spanOrdinal: item.span.spanOrdinal,
                )
                guard selectedPriorities[key] == nil else { continue }
                addWithNeighbours(item, cap: limit)
            }
        }

        if recencySpans > 0 {
            let chapterSpans = Array(
                admittedSpans
                    .filter { $0.volumeIndex == currentVolumeIndex && $0.span.spineIndex == currentBoundary.spineIndex }
                    .suffix(recencySpans),
            )
            let immediateCount = min(Limits.immediateRecencySpans, chapterSpans.count)
            let immediateStart = chapterSpans.count - immediateCount
            for (index, item) in chapterSpans.enumerated() {
                let key = SpanKey(
                    volumeIndex: item.volumeIndex,
                    spineIndex: item.span.spineIndex,
                    spanOrdinal: item.span.spanOrdinal,
                )
                if index >= immediateStart {
                    selectedPriorities[key] = min(selectedPriorities[key] ?? 1, 1)
                } else if selectedPriorities[key] == nil {
                    // Lower priority value is kept longer; drop oldest recency
                    // spans first when a full prompt trims its tail.
                    selectedPriorities[key] = 10_000 + (immediateStart - 1 - index)
                }
            }
        }

        return selectedPriorities
            .sorted {
                ($0.key.volumeIndex, $0.key.spineIndex, $0.key.spanOrdinal)
                    < ($1.key.volumeIndex, $1.key.spineIndex, $1.key.spanOrdinal)
            }
            .compactMap { key, priority in
                guard let item = spanByKey[key] else { return nil }
                return (volumeIndex: item.volumeIndex, span: item.span, priority: priority)
            }
    }
}

/// One embedded span's metadata and L2-normalised vector read out of `embed_span`.
public struct EmbeddedSpan: Sendable {
    public let spineIndex: Int
    public let spanOrdinal: Int
    public let startOrdinal: Int
    public let endOrdinal: Int
    public let startOffset: Int
    public let endOffset: Int
    public let vector: [Float]

    public init(
        spineIndex: Int,
        spanOrdinal: Int,
        startOrdinal: Int,
        endOrdinal: Int,
        startOffset: Int,
        endOffset: Int,
        vector: [Float],
    ) {
        self.spineIndex = spineIndex
        self.spanOrdinal = spanOrdinal
        self.startOrdinal = startOrdinal
        self.endOrdinal = endOrdinal
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.vector = vector
    }
}
