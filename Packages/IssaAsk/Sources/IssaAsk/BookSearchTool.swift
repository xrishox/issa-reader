import Foundation
import IssaCore
import Synchronization

/// The one way a model is allowed to ask for more of the book, in terms any
/// model can call: one string in, numbered excerpts out.
///
/// The reader chose this: the app searches first, and the model may refine.
/// Everything about the shape of it is a bound rather than a capability.
///
/// - **The book and the boundary are captured at `init`**, from the same values
///   the first-pass retrieval used, and every call goes through the same
///   `AskIndexStore.retrieve` with the same SQL clause. There is no path through
///   this type that can reach a passage the reader has not read, or a passage
///   from a book they are not reading, whatever the model asks for.
/// - **Two calls**, after which it says so in words the model can act on.
/// - **Roughly 300 tokens back**, because the answer still has to fit in the
///   window beside the excerpts that are already there.
///
/// Free of FoundationModels so a model that runs its own tool loop over HTTP —
/// a reader's own Anthropic or OpenAI key — can call it. Apple's models reach
/// it through `SearchBookTool`, which wraps this as a `FoundationModels.Tool`.
///
/// **Calls run one at a time.** A model that issues two searches in one turn
/// would otherwise have both read the same next ordinal before either recorded
/// what it emitted, numbering two different excerpts `[7]` — and a citation of
/// 7 would open whichever was recorded last. The provider wire also asks for
/// one call per turn; this makes the numbering right whatever a model does.
public final class BookSearchTool: AskTool {
    public let name = "searchBook"

    /// Written in the second person and stating the bound, because the model
    /// reads this as instructions and behaves better when it knows the limit
    /// before it hits it.
    public static let description = """
    Search the part of the book the reader has already read for more excerpts. \
    Use this only when the excerpts you were given do not answer the question. \
    You may search at most twice.
    """

    /// The argument's description, shared by every schema this tool is
    /// described in, so Apple's `@Guide` and the JSON schema cannot drift.
    public static let queryDescription =
        "Words to look for, such as a character's name or a thing that happened."

    public var toolDescription: String {
        if activeScope.withLock({ $0?.isSeries }) == true {
            let limit = callLimit == 2 ? "twice" : "\(callLimit) times"
            return "Search the earlier books the reader has finished and the part of this book they have already read for more excerpts. Use this only when the excerpts you were given do not answer the question. You may search at most \(limit)."
        }
        return callLimit == 2 ? Self.description : Self.description.replacingOccurrences(
            of: "You may search at most twice.", with: "You may search at most \(callLimit) times.",
        )
    }
    public let callLimit: Int
    /// How many passages one search may return, and roughly how many tokens
    /// of them. Apple's 4K on-device model gets 2 and 300; a reader's own
    /// provider, with a window hundreds of times larger, gets more.
    let passageLimit: Int
    let tokenCap: Int

    /// The search a reader's own provider gets: four searches of up to eight
    /// passages, about 3,000 tokens each.
    public static let providerSizing = (calls: 4, passages: 8, tokens: 3_000)

    /// Minimum tool token cap needed before returning merged semantic spans
    /// (~300 tokens each) instead of native short passages.
    static let minimumSemanticTokenCap = 600

    /// The tool's one argument as a JSON schema, for a model reached over
    /// HTTP. Strict-mode shaped (`additionalProperties: false`, every property
    /// required), which both providers accept.
    public static let parametersJSONSchema = """
    {"type":"object","properties":{"query":{"type":"string","description":"\(queryDescription)"}},\
    "required":["query"],"additionalProperties":false}
    """

    /// What the model is told once it has spent its searches. Phrased as an
    /// instruction rather than an error: a 3B model handed "error" tends to
    /// apologise and stop, where this makes it answer from what it has.
    public static let exhausted = "No more searches are available; answer from what you have."
    static let noMatches = "Nothing in the part of the book the reader has read matches that."
    static let alreadyShown = "Matching passages were already shown earlier in the conversation; check those excerpts or search with different terms."

    /// Roughly. Counted with the builder's character estimate rather than the
    /// model's tokeniser: this runs mid-generation, where an await on the
    /// tokeniser is latency the reader is watching.
    public static let defaultTokenCap = 300
    /// How many passages one search may return, before the token cap trims it
    /// further.
    public static let defaultPassageLimit = 2

    private let store: AskIndexStore
    /// Captured at `init` alongside the boundary and for the same reason: one
    /// store holds every book on the shelf, and a search that named its book
    /// later than this could be answered from whichever book was opened since.
    private let bookUUID: String
    private let boundary: ReadingBoundary
    /// Non-nil when searching across earlier series volumes alongside the open book;
    /// updated by `AskEngine` whenever the effective scope is guarded or narrowed.
    private let activeScope: Mutex<AskScope?>
    private let budget = SearchBudget()
    /// One call at a time, so each numbers from where the last one stopped.
    private let gate = AskTurnstile()
    /// Applied to the excerpts' text before the model sees it — the reader's own
    /// key strips the title, the author and chapter headings (`BookIdentityScrubber`).
    private let render: @Sendable (Passage) -> String
    /// Optional on-device embedder so follow-up `searchBook` calls also benefit
    /// from semantic + FTS5 RRF retrieval when the book's read spans are ready.
    private let embedder: (any EmbeddingModel)?
    private let semanticOptions: AskProfile.SemanticOptions?

    /// How many times the model called this tool during the last generation —
    /// for the accuracy study, which measures whether a model uses it at all.
    public func callsMade() async -> Int { await budget.calls }

    public init(
        store: AskIndexStore, bookUUID: String, boundary: ReadingBoundary,
        render: @escaping @Sendable (Passage) -> String = { $0.displayText },
        callLimit: Int = 2, passageLimit: Int = BookSearchTool.defaultPassageLimit,
        tokenCap: Int = BookSearchTool.defaultTokenCap,
        embedder: (any EmbeddingModel)? = nil,
        semanticOptions: AskProfile.SemanticOptions? = nil,
        scope: AskScope? = nil,
    ) {
        self.store = store
        self.bookUUID = bookUUID
        self.boundary = boundary
        self.activeScope = Mutex(scope)
        self.render = render
        self.callLimit = callLimit
        self.passageLimit = passageLimit
        self.tokenCap = tokenCap
        self.embedder = embedder
        self.semanticOptions = semanticOptions
    }

    /// Updates the tool's active series scope to match `AskEngine`'s guarded
    /// and narrowed scope so dropped or unguarded volumes are never searched.
    func setScope(_ scope: AskScope?) {
        activeScope.withLock { $0 = scope }
    }

    // MARK: - AskTool

    public func beginGeneration(numberingFrom firstOrdinal: Int) async {
        await budget.begin(numberingFrom: firstOrdinal, excluding: [])
    }

    public func beginGeneration(numberingFrom firstOrdinal: Int, excluding shown: [Passage]) async {
        await budget.begin(numberingFrom: firstOrdinal, excluding: shown)
    }

    public func passagesShown() async -> [Int: Passage] {
        await budget.shown
    }

    public var parametersJSONSchema: String? { Self.parametersJSONSchema }

    public func call(query: String) async -> String {
        await gate.withTurn { await self.search(query) }
    }

    private func search(_ query: String) async -> String {
        guard let firstOrdinal = await budget.spend(limit: callLimit) else {
            return Self.exhausted
        }
        // The same retrieval the first pass used, which is the point: the tool
        // used to call `QueryTerms.extract` with no known names, so a name the
        // book invented — the ones readers ask about — was not a name to it at
        // all, and the model's follow-up search returned the wrong paragraphs.
        //
        // `allowsFastPath: false`: the model has already been called, and
        // handing it a finished sentence in place of excerpts is not a search
        // result. `recencyPassages: 0`: the pages just read are already in the
        // prompt, and a search should return what matched it — without this a
        // search with one hit came back padded with a recent passage that did
        // not mention the word at all.
        let useSemantic = tokenCap >= Self.minimumSemanticTokenCap
        let excluded = await budget.excludedPassages()
        // Keep single-turn searches (`excluded.isEmpty`) identical to upstream;
        // only follow-up searches widen retrieval to compensate for already-shown
        // excerpts and include ±1 neighbouring spans.
        let toolNeighbours = !excluded.isEmpty && tokenCap >= Self.providerSizing.tokens ? 1 : 0
        let fetchLimit = excluded.isEmpty
            ? passageLimit
            : min(48, passageLimit * 2 + excluded.count / 2)
        let toolSemanticOptions = useSemantic ? semanticOptions.map { _ in
            AskProfile.SemanticOptions.search(passages: fetchLimit, neighbourRadius: toolNeighbours)
        } : nil
        let scope = activeScope.withLock { $0 }
        let retrieval: AskRetriever.Retrieval?
        if let scope, scope.isSeries {
            let seriesRetriever = SeriesRetriever(
                store: store, scope: scope, recencyPassages: 0, reservesCurrentFloor: false,
            )
            retrieval = (try? await seriesRetriever.retrieveWithSemantic(
                question: query,
                limit: fetchLimit,
                embedder: useSemantic ? embedder : nil,
                semanticOptions: toolSemanticOptions,
            ))?.retrieval
        } else {
            let retriever = AskRetriever(
                store: store, bookUUID: bookUUID, boundary: boundary, allowsFastPath: false,
                recencyPassages: 0,
            )
            let semanticRetriever = useSemantic ? embedder.map {
                SemanticRetriever(
                    store: store, bookUUID: bookUUID, boundary: boundary, embedder: $0,
                )
            } : nil
            retrieval = (try? await retriever.retrieveWithSemantic(
                question: query,
                limit: fetchLimit,
                semanticRetriever: semanticRetriever,
                semanticOptions: toolSemanticOptions,
            ))?.retrieval
        }
        var ranked: [PassageRanker.Ranked] = []
        var hadMatchesBeforeDedup = false
        // The best two, not the first two. Retrieval hands these back in book
        // order, so a `prefix` here spent the model's search on whichever two
        // excerpts happened to come earliest in the book.
        if case let .evidence(found, _) = retrieval {
            hadMatchesBeforeDedup = !found.isEmpty
            let fresh = excluded.isEmpty ? found : found.filter { !$0.passage.isCovered(by: excluded) }
            ranked = PassageRanker.best(fresh, count: passageLimit)
        }
        // Counts only, never the query: whether the model searches at all — and
        // what that costs in seconds — is the measurement the tool ships behind
        // a kill switch for, and there is no other way to see it from outside.
        IssaLog.debug("ask tool searched", ["found": String(ranked.count)])
        guard !ranked.isEmpty else {
            return hadMatchesBeforeDedup ? Self.alreadyShown : Self.noMatches
        }
        let bookLabel: (Passage) -> String? = { [scope] passage in
            scope?.bookLabel(for: passage)
        }
        let (text, shown) = Self.excerpts(
            ranked.map(\.passage), numberingFrom: firstOrdinal, render: render,
            tokenCap: tokenCap, bookLabel: bookLabel,
        )
        await budget.record(shown)
        return text
    }

    /// Numbered excerpts in the prompt's own format, continuing its numbering,
    /// capped at roughly `tokenCap`.
    ///
    /// The last passage is truncated at a word boundary rather than dropped when
    /// it is the only one: the model asked for something, and a sentence of it
    /// is more use than being told there was nothing.
    ///
    /// - Returns: the text, and the passages that made it into it by the ordinal
    ///   they were given. Fewer than were offered whenever the token cap bit,
    ///   which is exactly why the count is reported rather than assumed.
    static func excerpts(
        _ passages: [Passage], numberingFrom firstOrdinal: Int,
        render: (Passage) -> String = { $0.displayText }, tokenCap: Int = BookSearchTool.defaultTokenCap,
        bookLabel: (Passage) -> String? = { _ in nil },
    ) -> (text: String, shown: [Int: Passage]) {
        var lines: [String] = []
        var shown: [Int: Passage] = [:]
        var spent = 0
        for (offset, passage) in passages.enumerated() {
            let ordinal = firstOrdinal + offset
            let location = bookLabel(passage).map { "Book \($0), Section \(passage.spineIndex + 1)" }
                ?? "Section \(passage.spineIndex + 1)"
            let head = "[\(ordinal)] (\(location)) "
            let room = tokenCap - spent - AskPromptBuilder.estimatedTokens(head)
            guard room > 20 || lines.isEmpty else { break }
            let body = truncated(render(passage), toTokens: max(room, 20))
            lines.append(head + body)
            shown[ordinal] = passage
            spent += AskPromptBuilder.estimatedTokens(head + body)
            if spent >= tokenCap { break }
        }
        return (lines.joined(separator: "\n\n"), shown)
    }

    static func truncated(_ text: String, toTokens tokens: Int) -> String {
        guard AskPromptBuilder.estimatedTokens(text) > tokens else { return text }
        let characters = Int(Double(tokens) * AskPromptBuilder.Budget.charactersPerToken)
        let clipped = text.prefix(max(characters, 1))
        guard let lastSpace = clipped.lastIndex(of: " ") else { return String(clipped) }
        return String(clipped[..<lastSpace]) + "…"
    }
}

// MARK: -

/// The tool's per-generation state, off the tool's own storage so the tool can
/// stay `Sendable` while the session calls it from wherever it likes.
///
/// The excerpt map lives here rather than on the tool for the same reason the
/// counter does, and it is why `passagesShown()` costs the tool no new mutable
/// state at all.
private actor SearchBudget {
    private var used = 0
    private var nextOrdinal = 1
    /// Every excerpt this generation has handed the model, by its ordinal.
    /// Cleared by `begin`, because a context-window retry is a fresh session
    /// whose prompt has a different number of excerpts in it.
    private(set) var shown: [Int: Passage] = [:]
    /// Passages already shown in the conversation before this tool call, so
    /// searches skip repeats and surface genuinely new evidence.
    private var priorExcluded: [Passage] = []

    /// How many times the model called the tool in this generation.
    var calls: Int { used }

    func begin(numberingFrom ordinal: Int, excluding: [Passage] = []) {
        used = 0
        nextOrdinal = max(ordinal, 1)
        shown = [:]
        priorExcluded = excluding
    }

    func excludedPassages() -> [Passage] {
        // Only deduplicate and widen when prior turns already showed excerpts;
        // single-turn searches stay identical to upstream across every tool call.
        priorExcluded.isEmpty ? [] : priorExcluded + Array(shown.values)
    }

    /// The ordinal to number this call's excerpts from, or nil when the budget
    /// is spent.
    func spend(limit: Int) -> Int? {
        guard used < limit else { return nil }
        used += 1
        return nextOrdinal
    }

    /// What a call actually emitted, so the next one numbers from where it
    /// stopped.
    ///
    /// This used to advance by `passageLimit` whatever happened, while
    /// `excerpts` numbered consecutively from what it really wrote — so one
    /// match, a token cap that bit, or a search that found nothing left a hole:
    /// the model was handed `[7]` and then `[9]`, and every citation past the
    /// hole named an excerpt that did not exist.
    func record(_ excerpts: [Int: Passage]) {
        shown.merge(excerpts) { _, latest in latest }
        nextOrdinal += excerpts.count
    }
}
