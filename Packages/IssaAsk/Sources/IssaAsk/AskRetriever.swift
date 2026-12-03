import Foundation
import GRDB
import IssaCore

/// Everything between a reader's question and the excerpts the model is shown.
///
/// The shape is "FTS narrows, sentences decide". The store returns a bounded,
/// book-ordered set of passages that must contain the subject; `EvidenceFinder`
/// splits only those and keeps the sentences that say something; the kinship
/// table answers outright when the book states one name and only one.
///
/// The splitting runs here rather than inside `AskIndexStore` on purpose. The
/// store is an actor that also deletes index files when a download goes, and a
/// two-thousand-sentence scan sitting on its executor would queue that deletion
/// behind CPU work for no reason.
public struct AskRetriever: Sendable {
    /// What retrieval decided.
    public enum Retrieval: Sendable {
        /// The question names something the book has not used yet, or nothing
        /// matched at all. Either way the honest answer is that the story has
        /// not revealed it, and the model is never asked.
        case notYet(unmet: [String])
        /// Excerpts for the model, and what kind of question produced them.
        case evidence([PassageRanker.Ranked], kind: QuestionKind)
        /// The book states the answer in so many words. The evidence comes
        /// with it so the caller can still show what it rests on.
        case answered(AskAnswer, evidence: [PassageRanker.Ranked])
    }

    /// Every number retrieval has an opinion about, in one place so a test can
    /// assert against the shipped ones.
    public enum Limits {
        /// How many of the book's names a question is read against. Generous:
        /// it costs one indexed query, and a name the list misses is a question
        /// that silently retrieves the wrong paragraphs.
        public static let knownNames = 200
        /// Excerpts for a question, whatever kind of question it is.
        ///
        /// Fifteen, not six. A 280-answer trial against a novel the model has
        /// *not* memorised scored six excerpts at 3.40/10 and twenty at 5.10;
        /// the earlier "fewer is better" finding came from books it knew by
        /// heart, where thin retrieval was quietly covered by recall. On an
        /// unmemorised book thin retrieval just produces fiction — at two
        /// excerpts the model called a metal "a drug that makes people forget
        /// things".
        ///
        /// One number for all four kinds of question, because until this was
        /// written down it reached exactly one of them: a recap took its own
        /// constant and identity and kinship ignored it outright, so the
        /// number anybody tuned was not the number a reader was answered with.
        public static let excerpts = 15
        /// The most excerpts any window is given, however large. Twenty is the
        /// most any trial has scored; thirty leaves room to measure past it
        /// without letting a future window send a quarter of the book.
        public static let excerptsCeiling = 30
        /// Excerpts for a window this size: `excerpts` at the 4,096 tokens the
        /// number was measured against, growing in proportion above it, and
        /// never fewer — a smaller window is trimmed by the prompt builder,
        /// which is the layer that can count.
        public static func excerpts(for contextSize: Int) -> Int {
            let tuned = AskPromptBuilder.Budget.tunedContextSize
            let scaled = excerpts * max(contextSize, tuned) / tuned
            return min(excerptsCeiling, scaled)
        }
        /// The BM25 pool a general question ranks. Raised from 40, which is
        /// where the sentence naming Ryn's brother was sitting at rank 50.
        public static let generalPool = 120
        /// The evidence scan's ceiling. In book order, so the three hundred it
        /// keeps are the earliest — where introductions live.
        public static let evidencePool = 300
        /// The passages just before the reader's position that every
        /// non-recap question is also shown, behind what the search found.
        /// Twelve passages is about 1,100 words — the page or two the reader
        /// has just turned. Measured in the 1.4.0 Ask review: on the
        /// regression set and an invented novella it took hand-graded
        /// answers from 19.5 to 23.5 of 26, with no spoiler and no passage
        /// past the boundary.
        public static let recencyPassages = 12
        /// Below this a kinship question is topped up with ordinary passages,
        /// so a book that states a relationship once is not answered from one
        /// sentence with no context around it. It is topped up to `limit`.
        public static let kinshipFloor = 3
    }

    private let store: AskIndexStore
    /// Which book, captured at `init` beside the boundary and for the same
    /// reason: one store serves every book on the shelf, so a retriever that
    /// left the book to be settled per query could have its second query
    /// answered from a different one than its first.
    private let bookUUID: String
    private let boundary: ReadingBoundary
    /// Whether the deterministic kinship table may answer without the model:
    /// `AskEngine.usesKinshipFastPath` for the engine, and false for the
    /// `searchBook` tool — the model has already been called, and handing it a
    /// finished sentence in place of excerpts is not a search result.
    private let allowsFastPath: Bool
    /// How many of the passages just read to add behind what the search found.
    /// Zero for the `searchBook` tool: the recent pages are already in the
    /// prompt, and a search result is what matched the search.
    private let recencyPassages: Int
    /// Per-call override for paratext filtering (`true` forces PR #21's filter
    /// on for earlier series volumes regardless of the reader's toggle).
    private let skipsParatext: Bool?
    /// Per-scope defense-in-depth hidden spines for earlier volumes (nil for
    /// single-book asks).
    private let extraHiddenSpines: Set<Int>?

    public init(
        store: AskIndexStore,
        bookUUID: String,
        boundary: ReadingBoundary,
        allowsFastPath: Bool = true,
        recencyPassages: Int = Limits.recencyPassages,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) {
        self.store = store
        self.bookUUID = bookUUID
        self.boundary = boundary
        self.allowsFastPath = allowsFastPath
        self.recencyPassages = recencyPassages
        self.skipsParatext = skipsParatext
        self.extraHiddenSpines = extraHiddenSpines
    }

    // MARK: - Asking

    public func retrieve(question: String, limit: Int = Limits.excerpts) async throws -> Retrieval {
        try await retrieveWithSemantic(
            question: question, limit: limit, semanticRetriever: nil, semanticOptions: nil,
        ).retrieval
    }

    /// Unified retrieval entry point for `AskEngine` that runs the exact same
    /// unmet-word guard, chronological recap, and kinship fast path before
    /// optionally serving semantic spans — leaving `Retrieval` source-compatible
    /// for every existing caller.
    public func retrieveWithSemantic(
        question: String,
        limit: Int = Limits.excerpts,
        semanticRetriever: SemanticRetriever?,
        semanticOptions: AskProfile.SemanticOptions?,
    ) async throws -> (retrieval: Retrieval, usedSemantic: Bool) {
        // The book's own names, bounded by the position, so an invented one the
        // general-purpose tagger misses ("Cheshire", "Ryn") is still recognised
        // as a name — and a character not yet met is still not.
        let known = (try? await store.topNames(
            in: bookUUID, before: boundary, limit: Limits.knownNames, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        )) ?? []
        // Thrown rather than defaulted: these decide which of the reader's
        // lower-case words the probe below checks, and an empty set would
        // quietly check fewer.
        let bookNames = try await store.nameWords(in: bookUUID)
        let terms = QueryTerms.extract(from: question, knownNames: known, bookNames: bookNames)

        // Every question, a recap's included. "What has happened so far?" names
        // nobody and probes nothing — but "What has happened to the Cheshire
        // Cat?" is a recap by its pattern, and skipping the probe for it took
        // the recap passages and let the model describe the Cat from memory
        // (R-04).
        let unmet = try await store.unmetWords(
            terms.nameCandidates, in: bookUUID, before: boundary, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        )
        // Retrieval is skipped when the answer is already known to be "not
        // yet": it would only cost a query whose results are thrown away.
        guard unmet.isEmpty else { return (.notYet(unmet: unmet), false) }

        guard !terms.isRecap else {
            // When semantic retrieval is active, targeted recap questions that
            // name a character or topic ("What has happened to X so far?",
            // "Remind me what happened at the bridge") should run through
            // semantic + FTS5 RRF retrieval (which already includes
            // current-chapter recency spans) instead of bypassing the embedder
            // and falling back to whole-book `everythingRead`.
            let isTargetedRecap = Self.namesATopic(terms)
            if isTargetedRecap, let semanticRetriever, let semanticOptions {
                do {
                    let sanitised = QueryTerms.sanitise(question)
                    if let semantic = try await semanticRetriever.retrieveIfReady(
                        sanitisedQuestion: sanitised,
                        knownNames: known,
                        bookNames: bookNames,
                        options: semanticOptions,
                        fallbackLimit: limit,
                    ), !semantic.isEmpty {
                        return (.evidence(semantic, kind: .recap), true)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    IssaLog.info("ask semantic recap fell back", [
                        "kind": String(describing: type(of: error)),
                    ])
                }
            }

            // Generic recap ("What has happened so far?"): stay on upstream's
            // chronological trailing passages (and `everythingRead` for provider
            // profiles) so unembedded books and generic recaps behave identically
            // to upstream.
            let recap = try await store.recapPassages(
                in: bookUUID, before: boundary, limit: limit, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
            )
            // A reader who opens the sheet before reading a word. The recap is
            // the first chip on it, so this is one tap away — and without the
            // guard it ran a generation over no excerpts at all, which is
            // several seconds spent asking the model about a book it was shown
            // none of. `.notYet(unmet: [])` is what every other branch returns
            // for "nothing retrieved", and "the story hasn't revealed that yet"
            // is literally true before the first indexed passage.
            guard !recap.isEmpty else { return (.notYet(unmet: []), false) }
            return (.evidence(Self.recapRanked(recap), kind: .recap), false)
        }

        // Optional on-device semantic span retrieval (~210w spans + FTS5 RRF).
        // When active, check the deterministic kinship fast path first so
        // verbatim `origin: .book` answers with exact sentence citations are
        // preserved; when no embedder is installed, skip straight to upstream's
        // verbatim retrieval + kinship order below.
        if let semanticRetriever, let semanticOptions {
            if allowsFastPath, case let .kinship(subject, relation, _, form) = terms.kind {
                let kinshipFound = try await evidence(for: terms, limit: limit)
                if let answer = KinshipExtractor.answer(
                    subject: subject, relation: relation, form: form, in: kinshipFound,
                    knownNames: Set(known.map { NameFinder.Name.key(for: $0) }),
                ) {
                    IssaLog.info("ask answered from the book's own sentence")
                    return (.answered(answer, evidence: EvidenceFinder.ranked(kinshipFound)), false)
                }
            }
            do {
                let sanitised = QueryTerms.sanitise(question)
                if let semantic = try await semanticRetriever.retrieveIfReady(
                    sanitisedQuestion: sanitised,
                    knownNames: known,
                    bookNames: bookNames,
                    options: semanticOptions,
                    fallbackLimit: limit,
                ), !semantic.isEmpty {
                    // For identity questions ("Who is X?"), preserve upstream's
                    // top earliest-introduction passages alongside semantic hits
                    // so character introductions are never displaced on long books.
                    if case .identity = terms.kind {
                        let introEvidence = (try? await evidence(for: terms, limit: 2)) ?? []
                        let merged = Self.mergingIdentityIntros(
                            EvidenceFinder.ranked(introEvidence),
                            into: semantic,
                        )
                        return (.evidence(merged, kind: terms.kind), true)
                    }
                    return (.evidence(semantic, kind: terms.kind), true)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                IssaLog.info("ask semantic retrieval fell back", [
                    "kind": String(describing: type(of: error)),
                ])
            }
        }

        var found = try await evidence(for: terms, limit: limit)
        if found.isEmpty, terms.kind.subject != nil {
            // A subject the book uses but never says anything about. Better a
            // paragraph that mentions them than the sentinel.
            found = try await general(terms, subject: nil, limit: limit)
        }
        guard !found.isEmpty else { return (.notYet(unmet: []), false) }

        if allowsFastPath, case let .kinship(subject, relation, _, form) = terms.kind,
           let answer = KinshipExtractor.answer(
               subject: subject, relation: relation, form: form, in: found,
               knownNames: Set(known.map { NameFinder.Name.key(for: $0) }),
           ) {
            IssaLog.info("ask answered from the book's own sentence")
            return (.answered(answer, evidence: EvidenceFinder.ranked(found)), false)
        }

        let ranked = EvidenceFinder.ranked(found)
        guard recencyPassages > 0 else { return (.evidence(ranked, kind: terms.kind), false) }
        let recent = try await store.recapPassages(
            in: bookUUID, before: boundary, limit: recencyPassages, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        )
        return (
            .evidence(
                Self.withRecency(ranked, recent: Self.inReadersChapter(recent, boundary: boundary)),
                kind: terms.kind,
            ),
            false,
        )
    }

    /// Boilerplate words that appear in generic recap phrasings ("What has
    /// happened so far?", "Catch me up", "Summarize the story") and do not
    /// indicate a targeted character or topic search.
    ///
    /// Any word that is not here makes a recap a search, so the list has to
    /// hold the ordinary ways of asking for one, not only its verbs: how much
    /// ("everything", "the last chapter"), up to when ("up to now", "until
    /// this point"), and the asking itself ("what I've read", "can I get").
    /// Without those, "Recap the last chapter" and "Summarize everything so
    /// far" were searched for the words "last" and "everything" and answered
    /// from whichever scenes matched, in place of the story in order. None of
    /// them names anyone or anything in a book. Android's list is the same
    /// (`AskRetriever.genericRecapWords`), and the two are changed together.
    static let genericRecapWords: Set<String> = [
        "happened", "happen", "happening", "recap", "summarise", "summarize",
        "summary", "catch", "remind", "read", "reading", "story", "book",
        "chapter", "give", "brief", "quick", "short", "events", "plot",
        // How much of it.
        "everything", "anything", "whole", "entire", "main", "important",
        "last", "previous", "latest", "recent", "few", "couple", "past",
        "chapters", "page", "pages", "part", "parts", "section", "sections",
        "things", "thing", "stuff", "points", "details", "overview",
        // Up to when.
        "now", "point", "until", "since", "beginning", "start", "time",
        "recently", "lately", "already", "yet", "today", "currently",
        // The asking.
        "i've", "i'm", "i'd", "we've", "get", "got", "need", "want", "like",
        "know", "let", "show", "write", "make", "help", "going", "gone",
        "went", "occurred", "briefly", "quickly", "basically",
    ]

    /// Whether a recap question names someone or something, and so is a
    /// search and not the story in order.
    ///
    /// A word names nothing when it is one a recap is asked in
    /// (`genericRecapWords`) or carries no signal at all
    /// (`QueryTerms.stopWords`). That goes for the question's names too,
    /// because `QueryTerms` calls a word a name whenever the book's name table
    /// has it, or has a name beginning with it: a book with "The Queen" in it
    /// makes "the" a name, one that opens a sentence with "Quick!" makes
    /// "quick" one, and every recap with either word in it was a search.
    ///
    /// A name the reader wrote as one, with its capital, always counts,
    /// whatever the word: a character may be called Will.
    static func namesATopic(_ terms: QueryTerms) -> Bool {
        func saysNothing(_ word: String) -> Bool {
            genericRecapWords.contains(word) || QueryTerms.stopWords.contains(word)
        }
        let named = terms.names.contains { name in
            let lowered = name.lowercased()
            return name != lowered || !saysNothing(lowered)
        }
        return named || terms.terms.contains { !saysNothing($0.lowercased()) }
    }

    /// Blends upstream's earliest-introduction passages for `.identity` questions
    /// into semantic spans at top priority (`0`), skipping any passage whose
    /// character range is already covered by a semantic span, and preserving
    /// reading order.
    static func mergingIdentityIntros(
        _ intros: [PassageRanker.Ranked],
        into semantic: [PassageRanker.Ranked],
    ) -> [PassageRanker.Ranked] {
        guard !intros.isEmpty else { return semantic }
        var combined = semantic
        for intro in intros {
            let p = intro.retrieved.passage
            let alreadyCovered = semantic.contains { item in
                let s = item.retrieved.passage
                return s.spineIndex == p.spineIndex && p.start >= s.start && p.end <= s.end
            }
            if !alreadyCovered {
                combined.append(PassageRanker.Ranked(retrieved: intro.retrieved, priority: 0))
            }
        }
        return combined.sorted {
            let a = $0.retrieved.passage, b = $1.retrieved.passage
            return (a.spineIndex, a.start, a.ordinal) < (b.spineIndex, b.start, b.ordinal)
        }
    }

    /// The recent passages that are in the spine item the reader is in.
    ///
    /// The recap query walks back across spine items, which for a recap is the
    /// point. For the top-up it is not: on the first pages of a book the twelve
    /// passages before the reader reach past Chapter 1 into whatever came
    /// before it, and a title page or copyright page the book never tagged is
    /// indexed like any chapter — so every question asked there sent the title
    /// and the author's name, which the prompt never sends (R-26). The book's
    /// structural tags cannot say where the story starts (see
    /// `EPUBPackage.frontMatter`), but the spine item the reader is standing
    /// in is story by definition. The cost is a reader on the first page of a
    /// later chapter, who loses the end of the previous one from the top-up;
    /// the search still reaches it.
    static func inReadersChapter(
        _ recent: [RetrievedPassage], boundary: ReadingBoundary,
    ) -> [RetrievedPassage] {
        recent.filter { $0.passage.spineIndex == boundary.spineIndex }
    }

    /// What the search found, with the pages just read behind it.
    ///
    /// The search finds the sentences that name the question's words; the
    /// answer is very often in the paragraphs around where the reader is,
    /// which name none of them. "What did Alice drink?" from the end of
    /// Chapter I retrieved her deciding the bottle was not marked poison and
    /// not the paragraph where she drinks it, and the model answered that she
    /// had not. The recent passages come from the same bounded query a recap
    /// uses, so they cannot reach past the reader.
    ///
    /// They rank behind everything the search found, so a small window drops
    /// them first, and a recent passage that overlaps a found excerpt is left
    /// out rather than sent twice. Book order, which is what the builder
    /// numbers and the model reads.
    static func withRecency(
        _ found: [PassageRanker.Ranked], recent: [RetrievedPassage],
    ) -> [PassageRanker.Ranked] {
        let offset = (found.map(\.priority).max() ?? -1) + 1
        let extra = recapRanked(recent).filter { candidate in
            !found.contains {
                $0.passage.spineIndex == candidate.passage.spineIndex
                    && $0.passage.start < candidate.passage.end
                    && candidate.passage.start < $0.passage.end
            }
        }.map { PassageRanker.Ranked(retrieved: $0.retrieved, priority: $0.priority + offset) }
        return (found + extra).sorted {
            ($0.passage.spineIndex, $0.passage.start) < ($1.passage.spineIndex, $1.passage.start)
        }
    }

    /// Shared FTS evidence lookup with subject-less fallback and named-recap
    /// search routing, used by `SeriesRetriever` so earlier volumes share the
    /// exact same FTS behaviour without duplicating `AskRetriever`'s queries.
    func evidenceForSeries(for terms: QueryTerms, limit: Int) async throws -> [Evidence] {
        // Named recaps ("What has happened to X so far?") must search for X
        // rather than returning trailing book endings from every earlier volume.
        var found: [Evidence]
        if terms.isRecap, Self.namesATopic(terms) {
            found = try await general(terms, subject: terms.kind.subject, limit: limit)
        } else {
            found = try await evidence(for: terms, limit: limit)
        }
        if found.isEmpty, terms.kind.subject != nil {
            found = try await general(terms, subject: nil, limit: limit)
        }
        return found
    }

    /// The sentences, before they are packaged. Public so a test can assert on
    /// the evidence itself rather than on what the prompt did with it.
    ///
    /// - Parameter limit: the ceiling on excerpts, and it reaches every branch.
    ///   It used to reach one: a recap took a constant of its own and the
    ///   identity and kinship paths ignored the argument entirely, so raising
    ///   the count raised it for general questions and for nothing else.
    public func evidence(
        for terms: QueryTerms, limit: Int = Limits.excerpts,
    ) async throws -> [Evidence] {
        switch terms.kind {
        case .recap:
            let recap = try await store.recapPassages(
                in: bookUUID, before: boundary, limit: limit, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
            )
            return EvidenceFinder.passages(Self.recapRanked(recap))
        case let .identity(subject):
            return try await identity(subject, limit: limit)
        case let .kinship(subject, relation, other, _):
            return try await kinship(
                terms, subject: subject, relation: relation, other: other, limit: limit,
            )
        case let .general(subject):
            return try await general(terms, subject: subject, limit: limit)
        }
    }

    /// A recap, read in order but priced by recency.
    ///
    /// The store hands these back in reading order, which is what the model
    /// must see — a recap read backwards is a worse recap. But "what has
    /// happened so far" is a question about the end of what has happened, so
    /// when the prompt will not fit it is the opening that should go, not the
    /// chapter the reader has just closed.
    static func recapRanked(_ recap: [RetrievedPassage]) -> [PassageRanker.Ranked] {
        recap.enumerated().map { index, passage in
            PassageRanker.Ranked(retrieved: passage, priority: recap.count - 1 - index)
        }
    }

    // MARK: - Identity

    /// "Who is X?" — the sentences that introduce X and the sentences that say
    /// what X is.
    ///
    /// Two queries for a multi-word name, because a book uses the full name
    /// once and the short form thereafter: *Alice* meets "a White Rabbit with
    /// pink eyes" in one paragraph and "the Rabbit" with its watch and its
    /// waistcoat in the next, and requiring both words of every passage throws
    /// away the second — which is the only one that says anything about him.
    ///
    /// The short form is admitted only from the full name's first appearance
    /// onwards. Before it, the head is a different thing entirely: "cat" ten
    /// chapters before the Cheshire Cat is Dinah, and a first mention taken
    /// from there would introduce the reader to the wrong animal.
    private func identity(_ subject: Subject, limit: Int) async throws -> [Evidence] {
        guard let strict = FTSQuery.all(subject.tokens) else { return [] }
        var passages = try await store.passages(
            matching: strict, in: bookUUID, before: boundary, order: .bookOrder,
            limit: Limits.evidencePool, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        )
        if subject.tokens.count > 1, let introduction = passages.first,
           let short = FTSQuery.all([subject.head]) {
            let anchor = (introduction.passage.spineIndex, introduction.passage.start)
            let shortForm = try await store.passages(
                matching: short, in: bookUUID, before: boundary, order: .bookOrder,
                limit: Limits.evidencePool, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
            ).filter { ($0.passage.spineIndex, $0.passage.start) >= anchor }
            passages = Self.merged(passages, shortForm)
        }
        logIfCapped(passages.count, kind: "identity")
        // Both ceilings: what this question is allowed, and what the finder
        // thinks is worth reading about one person however much room there is.
        return EvidenceFinder.identity(
            subject: subject, in: passages,
            limit: min(limit, EvidenceFinder.Limits.identityExcerpts),
        )
    }

    /// Two bounded results as one, in book order and still capped.
    static func merged(
        _ first: [RetrievedPassage], _ second: [RetrievedPassage],
    ) -> [RetrievedPassage] {
        var seen = Set<[Int]>()
        let all = (first + second).filter {
            seen.insert([$0.passage.spineIndex, $0.passage.ordinal]).inserted
        }
        return Array(
            all.sorted { ($0.passage.spineIndex, $0.passage.start)
                < ($1.passage.spineIndex, $1.passage.start) }
                .prefix(Limits.evidencePool),
        )
    }

    // MARK: - Kinship

    /// "Who is X's brother?" — sentences with a family word that are about X.
    ///
    /// The query requires X and asks for the relation's whole group, because a
    /// novel introduces a brother once and then uses his name: the sentence
    /// that answers the question may say "sibling" and never "brother".
    private func kinship(
        _ terms: QueryTerms, subject: Subject, relation: KinRelation?, other: Subject?,
        limit: Int,
    ) async throws -> [Evidence] {
        let pattern: FTS5Pattern? = {
            // "How are X and Y related?" and "Is Y X's brother?" are both
            // answered by the paragraph where the two of them appear together.
            if let other { return FTSQuery.all(subject.tokens + other.tokens) }
            let words = relation.map { Array(Set($0.forms).union($0.group)) } ?? KinRelation.allForms
            return FTSQuery.all(subject.tokens, andAnyOf: words)
        }()
        guard let pattern else { return [] }

        let passages = try await store.passages(
            matching: pattern, in: bookUUID, before: boundary, order: .bookOrder,
            limit: Limits.evidencePool, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        )
        logIfCapped(passages.count, kind: "kinship")
        // Both ceilings, as on the identity path: what this question is
        // allowed, and what the finder thinks is worth reading — a dozen
        // sentences all carrying the same family word stop adding anything.
        let found = EvidenceFinder.kinship(
            subject: subject, relation: relation, in: passages,
            limit: min(limit, EvidenceFinder.Limits.kinshipSentences),
        )
        guard found.count < Limits.kinshipFloor else { return found }

        // Too little to read. Top up with ordinary passages that still have to
        // contain the subject, so the model has some context rather than one
        // sentence standing on its own.
        //
        // Up to `limit`, and this is the half of the measured failure that
        // lived here: the top-up had its own constant of six, so *"who is
        // Corran again? he's Aldric's brother right?"* was answered from two
        // kin sentences and four passages, whatever the excerpt count said.
        let extra = try await general(terms, subject: subject, limit: limit - found.count)
        return Self.toppedUp(found, with: extra)
    }

    /// Kin sentences, with ordinary passages behind them for context.
    ///
    /// Two things the obvious version got wrong, both of which threw away the
    /// sentence the question was asked about.
    ///
    /// A top-up passage is a whole paragraph, and the paragraph a kin sentence
    /// was lifted *from* is one of the passages the same query returns. It is
    /// the same text twice, and it is the wider of the two windows, so it sorts
    /// ahead of the sentence and `EvidenceFinder.inBookOrder` keeps the
    /// paragraph and drops the sentence — which is how a fast path with the
    /// answer in front of it stopped firing. So any top-up whose range covers a
    /// kin sentence goes, and the shortfall (at most `kinshipFloor - 1`
    /// passages of context) is accepted rather than over-fetching to hide it.
    ///
    /// And the offset is one past the *highest* priority found, not the count of
    /// them: `EvidenceFinder.kinship` ends in `inBookOrder`, which drops
    /// overlapping windows, so the priorities it hands back can have gaps in
    /// them. Counting instead of measuring gives a context paragraph the same
    /// priority as a kin sentence, and `PassageRanker.best` breaks that tie on
    /// position — dropping the sentence that answers the question in favour of
    /// a paragraph that merely says the name.
    static func toppedUp(_ found: [Evidence], with extra: [Evidence]) -> [Evidence] {
        let context = extra.filter { passage in
            !found.contains {
                $0.excerpt.spineIndex == passage.excerpt.spineIndex
                    && passage.excerpt.range.contains($0.sentence.location)
            }
        }
        let offset = (found.map(\.priority).max() ?? -1) + 1
        return EvidenceFinder.inBookOrder(found + context.map {
            var piece = $0
            piece.priority += offset
            return piece
        })
    }

    // MARK: - General

    /// Everything else: BM25, with the subject required when there is one.
    ///
    /// The fallback to a plain OR matters. A subject the classifier picked up
    /// from a capital that was not a name would otherwise retrieve nothing at
    /// all, and the reader would be told the story had not revealed something
    /// it had.
    private func general(
        _ terms: QueryTerms, subject: Subject?, limit: Int,
    ) async throws -> [Evidence] {
        var candidates: [RetrievedPassage] = []
        if let subject {
            let others = Self.optionalTerms(terms, subject: subject)
            if let pattern = FTSQuery.all(subject.tokens, andAnyOf: others) {
                candidates = try await store.passages(
                    matching: pattern, in: bookUUID, before: boundary, order: .relevance,
                    limit: Limits.generalPool, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
                )
            }
        }
        if candidates.isEmpty {
            candidates = try await store.retrieve(
                terms: terms, in: bookUUID, before: boundary, limit: Limits.generalPool,
                skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
            )
        }
        guard !candidates.isEmpty else { return [] }
        return EvidenceFinder.passages(
            PassageRanker.rank(candidates, terms: terms, limit: max(1, limit)),
        )
    }

    /// The words a passage about the subject must have at least one of, beside
    /// the subject itself.
    ///
    /// **Not the subject's own family.** A subject that is a family word drags
    /// its whole group into the search tokens — "father" brings "mother",
    /// "parents", "papa" — and those are other ways of saying the subject, not
    /// further things a passage about it has to say.
    ///
    /// **And not "who" on its own.** "who", "whom" and "whose" stay search
    /// tokens because the ranker reads them as the sign that the answer is a
    /// person, and beside a content word they only widen the net. But when
    /// nothing else is left to require, requiring one of them asks every
    /// passage for a relative pronoun, so the subject is required alone.
    ///
    /// Together they lost a reported case. *Autobiography of Benjamin
    /// Franklin*'s name table holds "Father Abraham", so "Who is the author's
    /// father?" took `father` as its subject, and every passage had to contain
    /// "father" and one of "who", "mother", "parents"… — which "Josiah, my
    /// father, married young, and carried his wife with three children into
    /// New England" does not. Four passages came back, none saying who the
    /// father was, and the answer was assembled from an apprenticeship, a
    /// cutler and an epitaph.
    static func optionalTerms(_ terms: QueryTerms, subject: Subject) -> [String] {
        let family = Set(Kinship.groups(matching: subject.tokens).flatMap { $0 })
        let others = terms.searchTokens.filter {
            !subject.tokens.contains($0) && !family.contains($0)
        }
        return others.allSatisfy(QueryTerms.personWords.contains) ? [] : others
    }

    // MARK: - Logging

    /// Never the question and never the words: a log is exported by the reader
    /// and pasted into an email. The count is what says whether the cap is
    /// biting on a long book, which is the only thing that would need tuning.
    private func logIfCapped(_ count: Int, kind: String) {
        guard count >= Limits.evidencePool else { return }
        IssaLog.debug("ask evidence scan hit the cap", ["kind": kind, "passages": String(count)])
    }
}
