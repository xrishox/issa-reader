import Foundation
import IssaCore
import IssaEPUB

/// One question, one answer, bounded by where the reader has got to.
///
/// The engine owns the order of operations, and the order is the feature:
/// prepare the index, search *before the boundary*, rank, pack what fits, and
/// only then call the model. Nothing here reads the book directly; retrieval is
/// a SQL clause in `AskIndexStore` that cannot be persuaded to return a passage
/// from later in the book, and this actor's job is to never route around it.
///
/// An `actor` because the index handle and the tools' per-generation state need
/// one owner. Serialising the model is *not* one of its jobs and never could
/// be: `AskCoordinator` builds a fresh engine per question, so the turnstile
/// that used to live here served an audience of one, and two books meant two
/// concurrent generations. It is `AskTurnstile` now — one per process, passed
/// in.
///
/// Those two generations do not fail with `concurrentRequests`, whatever this
/// comment used to say. That error is per session — "a second prompt while it's
/// still responding to the first one" — and `SystemAnswerModel.answer` builds a
/// fresh `LanguageModelSession` for every generation, so two questions have two
/// sessions. What they run into is `rateLimited`, the process-wide one. Both
/// become `.busy`, so the reader's symptom and the fix are unchanged; the
/// reason is not.
public actor AskEngine {
    private let model: any AnswerModel
    /// Held publicly because the app also deletes indexes from it when a
    /// download goes, and there must be exactly one of these per process:
    /// two would open the same SQLite file twice.
    public nonisolated let store: AskIndexStore
    private let tools: [any AskTool]
    private let turnstile: AskTurnstile
    /// This engine's answer to `usesNucleusSampling`, defaulted from the kill
    /// switch below.
    ///
    /// Stored rather than read off the type at the point of use, because a
    /// constant read directly by the only function that consults it is a
    /// constant no test can vary: the sampled path had a seed, a threshold and
    /// a temperature, and every one of them was unreachable while the flag was
    /// `false` — including from the test written to prove the seed works.
    private let usesNucleusSampling: Bool
    /// How this engine asks its model: instructions, budgets, tool, reasoning.
    public nonisolated let profile: AskProfile
    /// Takes the book's name off what the model is sent, for a profile that
    /// asks for it. Built from the question's book (or merged across series
    /// volumes) when not handed one.
    private let scrubber: BookIdentityScrubber?
    /// Series scope captured at engine construction (nil for single-book asks).
    /// Locked to `(source, boundary)` on Turn 1 and narrowed if an earlier
    /// volume fails to index or classify.
    private var scope: AskScope?
    /// Optional on-device embedding model backing `profile.semantic`.
    private let embedder: (any EmbeddingModel)?
    /// The conversation this engine's provider is keeping while the sheet stays
    /// open, or nil for models that stay single-turn.
    private let thread: AskThread?
    /// Every bounded excerpt already shown in this conversation, by ordinal.
    private var shown: [Int: Passage] = [:]
    /// The last vetted exchange in this conversation, used only to anchor
    /// follow-up retrieval for pronouns and short continuations. Never stores a
    /// refused turn.
    private var lastExchange: (question: String, answer: String)?
    /// Turn 1 answered locally without calling the model (e.g. kinship fast
    /// path), held until the first model follow-up carries it into the thread.
    private var seededExchange: (question: String, answer: String, evidence: [PassageRanker.Ranked])?
    /// Where the first question was asked. Every follow-up uses this pair and
    /// never reads a later position from the reader.
    private var asked: (source: BookSource, boundary: ReadingBoundary)?

    /// Effective scope after any failed/unclassified earlier volumes were
    /// dropped, so the UI footer always reflects what was actually searched.
    public func effectiveScope() -> AskScope? { scope }

    /// Whether this conversation has reached the model's context limit and
    /// stopped offering follow-ups rather than degrading retrieval quality.
    public nonisolated var isConversationFull: Bool { thread?.isFull == true }

    /// Whether at least one vetted provider answer has been committed and the
    /// thread still has room for a full-quality follow-up.
    public nonisolated var canFollowUp: Bool { thread?.hasHistory == true && !isConversationFull }

    /// - Parameter tools: the `searchBook` tool, or nothing. The app's engine
    ///   is built by `forQuestion(model:store:bookUUID:boundary:turnstile:)`,
    ///   which decides; this parameter is how a test builds one without it.
    /// - Parameter turnstile: the process's one turn at the on-device model.
    ///   Defaulted so a test that only cares about one question writes nothing,
    ///   and so an engine on its own behaves exactly as it did; the app passes
    ///   the same one to every engine it builds, which is the whole point of
    ///   the type.
    /// - Parameter usesNucleusSampling: defaulted from the kill switch, so the
    ///   app passes nothing and gets the shipped behaviour. It exists so the
    ///   sampled path — seed, threshold, temperature — is reachable at all;
    ///   while it was a bare constant the only test of the seed compared two
    ///   greedy option values and could not fail.
    public init(
        model: any AnswerModel,
        store: AskIndexStore,
        tools: [any AskTool] = [],
        turnstile: AskTurnstile = AskTurnstile(),
        usesNucleusSampling: Bool = AskEngine.usesNucleusSampling,
        profile: AskProfile = .shipped,
        scrubber: BookIdentityScrubber? = nil,
        scope: AskScope? = nil,
        embedder: (any EmbeddingModel)? = nil,
        thread: AskThread? = nil,
    ) {
        self.model = model
        self.store = store
        self.tools = tools
        self.turnstile = turnstile
        self.usesNucleusSampling = usesNucleusSampling
        self.profile = profile
        self.scrubber = scrubber
        self.scope = scope
        self.embedder = embedder
        self.thread = thread
    }

    // MARK: - The app's engine

    /// Whether the model is offered the `searchBook` tool.
    ///
    /// On, as 1.3.0 shipped it, by the reader's decision in 1.4.0. The 1.4.0
    /// Ask review measured the 27 model calling it 0 times in 180 asks once
    /// the prompt carried the excerpts, at about half a second's cost before
    /// the first word; it stays as the model's way to look further when the
    /// excerpts fall short.
    ///
    /// Since 1.8.0 this is only `AskProfile.shipped`'s default — 1.7.1's
    /// engine, kept for the study to compare against. What the app offers is
    /// each profile's own `usesSearchTool`: off on the device (`.device`), on
    /// for Apple's servers (`.cloud`).
    public static let usesSearchTool = true

    /// The engine a reader's question is answered by — the one place it is
    /// built, so the app and `RegressionRun` cannot drift apart again. Until
    /// 1.4.0 the app registered the tool and the regression suite did not, so
    /// the suite measured a configuration no reader was answered with.
    ///
    /// Per question, because the tool captures the book and the boundary,
    /// which is what makes it unable to reach past the reader whatever the
    /// model asks for.
    ///
    /// - Parameter package: the book, for a profile that scrubs its name from
    ///   what is sent — the search tool's results are scrubbed the same way.
    public static func forQuestion(
        model: any AnswerModel,
        store: AskIndexStore,
        bookUUID: String,
        boundary: ReadingBoundary,
        turnstile: AskTurnstile = AskTurnstile(),
        profile: AskProfile = .device,
        package: EPUBPackage? = nil,
        embedder: (any EmbeddingModel)? = nil,
        threadCacheKey: String? = nil,
    ) -> AskEngine {
        let scrubber = profile.scrubsBookIdentity ? package.map(BookIdentityScrubber.init) : nil
        return makeEngine(
            model: model, store: store, bookUUID: bookUUID, boundary: boundary,
            turnstile: turnstile, profile: profile, scrubber: scrubber, scope: nil,
            embedder: embedder, threadCacheKey: threadCacheKey,
        )
    }

    /// Series-aware factory: builds a merged series scrubber and binds
    /// `searchBook` to `scope` when `scope.isSeries` is true. Delegates to the
    /// single-book path when `scope` has no earlier volumes so single-book asks
    /// stay byte-for-byte identical.
    public static func forQuestion(
        model: any AnswerModel,
        store: AskIndexStore,
        scope: AskScope,
        turnstile: AskTurnstile = AskTurnstile(),
        profile: AskProfile = .device,
        embedder: (any EmbeddingModel)? = nil,
        threadCacheKey: String? = nil,
    ) -> AskEngine {
        guard scope.isSeries else {
            return forQuestion(
                model: model, store: store,
                bookUUID: scope.current.bookUUID, boundary: scope.current.boundary,
                turnstile: turnstile, profile: profile, package: scope.current.source.package,
                embedder: embedder, threadCacheKey: threadCacheKey,
            )
        }
        let scrubber = profile.scrubsBookIdentity
            ? BookIdentityScrubber(
                primary: scope.current.source.package,
                others: scope.earlier.map(\.source.package),
            )
            : nil
        return makeEngine(
            model: model, store: store, bookUUID: scope.current.bookUUID,
            boundary: scope.current.boundary, turnstile: turnstile, profile: profile,
            scrubber: scrubber, scope: scope, embedder: embedder,
            threadCacheKey: threadCacheKey,
        )
    }

    private static func makeEngine(
        model: any AnswerModel,
        store: AskIndexStore,
        bookUUID: String,
        boundary: ReadingBoundary,
        turnstile: AskTurnstile,
        profile: AskProfile,
        scrubber: BookIdentityScrubber?,
        scope: AskScope?,
        embedder: (any EmbeddingModel)?,
        threadCacheKey: String?,
    ) -> AskEngine {
        // One renderer for the prompt and for the search's results, so a
        // profile that scrubs never sends an unscrubbed excerpt through the tool.
        let render: AskPromptBuilder.Render
        if let scrubber {
            render = { @Sendable passage in scrubber.scrub(passage.displayText) }
        } else {
            render = { @Sendable passage in passage.displayText }
        }
        var tools: [any AskTool] = []
        if profile.usesSearchTool {
            if model.runsItsOwnToolLoop {
                // A model that calls tools by name over HTTP: the search
                // without FoundationModels, so it works where Apple
                // Intelligence does not.
                let size = BookSearchTool.providerSizing
                tools = [BookSearchTool(
                    store: store, bookUUID: bookUUID, boundary: boundary, render: render,
                    callLimit: size.calls, passageLimit: size.passages, tokenCap: size.tokens,
                    embedder: embedder, semanticOptions: profile.semantic, scope: scope,
                )]
            } else {
                #if canImport(FoundationModels) && !os(tvOS)
                tools = [SearchBookTool(
                    store: store, bookUUID: bookUUID, boundary: boundary,
                    render: render, scope: scope,
                )]
                #endif
            }
        }
        return AskEngine(
            model: model, store: store, tools: tools, turnstile: turnstile, profile: profile,
            scrubber: scrubber, scope: scope, embedder: embedder,
            thread: model.runsItsOwnToolLoop ? AskThread(id: threadCacheKey ?? UUID().uuidString) : nil,
        )
    }

    // MARK: - Index

    /// Builds this book's index if it is missing or stale.
    ///
    /// Separate from `ask` so the sheet can start it the moment it opens, while
    /// the reader is still typing: on a long illustrated book the build is the
    /// larger half of the first question's latency.
    @discardableResult
    public func prepareIndex(
        source: BookSource,
        progress: (@Sendable (AskPhase) -> Void)? = nil,
    ) async throws -> Bool {
        do {
            return try await store.prepare(source: source, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Never the title, never the question — a log is exported by the
            // reader and pasted into an email.
            IssaLog.error("ask index failed", ["kind": String(describing: type(of: error))])
            throw AskFailure.indexFailed
        }
    }

    /// Warms the model while the reader looks at the chips.
    ///
    /// Skipped rather than queued when a question already holds the turn: what
    /// a prewarm would load, that question has loaded already.
    public func prewarm() async {
        await turnstile.ifFree { await self.model.prewarm() }
    }

    /// The chips under the question field.
    ///
    /// Falls back to the generic pair when the index is not built yet, so the
    /// sheet has something to draw immediately rather than empty capsules that
    /// fill in eight seconds later.
    public func suggestions(source: BookSource, boundary: ReadingBoundary) async -> [String] {
        guard await store.isPrepared(source: source),
              let names = try? await store.topNames(
                  in: source.bookUUID, before: boundary,
                  limit: AskSuggestions.namesWanted,
              )
        else { return AskSuggestions.chips(topNames: []) }
        return AskSuggestions.chips(topNames: names)
    }

    // MARK: - Asking

    /// Everything that happens between the question and the answer.
    ///
    /// A stream rather than an awaited value because the phases and the partial
    /// text are the difference between "seven seconds of spinner" and a sheet
    /// that is visibly working; and because the reader may close the sheet and
    /// get a notification, which needs the job to outlive the view either way.
    ///
    /// Cancelling the consuming task cancels the whole pipeline — the index
    /// build between chapters, the retrieval, and the generation between
    /// snapshots.
    public nonisolated func ask(
        question: String,
        source: BookSource,
        boundary: ReadingBoundary,
    ) -> AsyncThrowingStream<AskEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.perform(
                    question: question, source: source, boundary: boundary, into: continuation,
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Asks the next question of the same open sheet.
    ///
    /// Takes no book and no boundary: a follow-up is answered against the first
    /// question's locked boundary, the same one `forQuestion` bound the search
    /// tool to, so reading ahead while the sheet is open can never widen what
    /// the model sees.
    public nonisolated func followUp(question: String) -> AsyncThrowingStream<AskEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard let asked = await self.asked else {
                    continuation.finish(throwing: AskFailure.other(AskFailure.couldNotAnswer))
                    return
                }
                await self.perform(
                    question: question, source: asked.source, boundary: asked.boundary,
                    into: continuation,
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func perform(
        question: String,
        source: BookSource,
        boundary: ReadingBoundary,
        into continuation: AsyncThrowingStream<AskEvent, any Error>.Continuation,
    ) async {
        do {
            try await answer(
                question: question, source: source, boundary: boundary, into: continuation,
            )
            continuation.finish()
        } catch is CancellationError {
            // Not a failure the reader is told about: they asked for it. The
            // stream ends without `.answered`, which is what the sheet reads as
            // "cancelled".
            thread?.drop()
            continuation.finish()
        } catch {
            thread?.drop()
            continuation.finish(throwing: Self.failure(for: error))
        }
    }

    private func answer(
        question: String,
        source: BookSource,
        boundary: ReadingBoundary,
        into continuation: AsyncThrowingStream<AskEvent, any Error>.Continuation,
    ) async throws {
        try Task.checkCancellation()
        // Before anything expensive: a book the model has no language for will
        // fail at the last step otherwise, after a full index build.
        guard model.supportsLanguage(source.language) else { throw AskFailure.unsupportedLanguage }

        try await prepareIndex(source: source) { phase in continuation.yield(.phase(phase)) }
        if var activeScope = scope, activeScope.isSeries {
            if asked == nil {
                activeScope = activeScope.locked(source: source, boundary: boundary)
            }
            var failedUUIDs: Set<String> = []
            for volume in activeScope.earlier {
                try Task.checkCancellation()
                do {
                    try await prepareIndex(source: volume.source) { phase in
                        continuation.yield(.phase(phase))
                    }
                    if !(await store.isParatextClassified(in: volume.bookUUID)) {
                        failedUUIDs.insert(volume.bookUUID)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    IssaLog.info("ask earlier volume skipped", [
                        "kind": String(describing: type(of: error)),
                    ])
                    failedUUIDs.insert(volume.bookUUID)
                }
            }
            activeScope = activeScope.dropping(failedUUIDs: failedUUIDs)
            if activeScope.isSeries {
                let needsGuards = activeScope.earlier.contains { $0.extraHiddenSpines == nil }
                if needsGuards {
                    do {
                        activeScope = try await store.guardingEarlierVolumes(in: activeScope)
                    } catch {
                        IssaLog.error("ask earlier volume guard failed", [
                            "kind": String(describing: type(of: error)),
                        ])
                        let allEarlier = Set(activeScope.earlier.map(\.bookUUID))
                        activeScope = activeScope.dropping(failedUUIDs: allEarlier)
                    }
                }
            }
            scope = activeScope
            updateToolScopes(to: activeScope.isSeries ? activeScope : nil)
            if activeScope.isSeries {
                await store.reserveSpanCache(books: activeScope.volumes.count)
            }
        }

        if asked == nil { asked = (source, boundary) }
        if thread?.isFull == true { throw AskFailure.tooMuchContext }
        thread?.drop()
        let followsUp = thread?.hasHistory == true
        let sanitised = QueryTerms.sanitise(question)
        let isContinuation = followsUp && lastExchange != nil && AskFollowUp.isContinuation(sanitised)
        let followUpLimit = AskFollowUp.retrievalLimit(
            isContinuation: isContinuation, shownCount: shown.count,
        )
        let followUpCeiling = AskFollowUp.passageCeiling(isContinuation: isContinuation)

        try Task.checkCancellation()
        continuation.yield(.phase(.retrieving))
        // Fifteen on the window the number was measured against, more on a
        // larger one: the builder packs to the ceiling, and the ceiling grows.
        // A follow-up already has the first turn's excerpts and recent pages in
        // front of the model, so it takes bounded ±1 neighbour hits instead.
        let retrievalLimit = followsUp
            ? followUpLimit
            : profile.excerptLimit ?? AskRetriever.Limits.excerpts(for: model.contextSize)
        let followUpSemantic = profile.semantic.map { _ in
            AskProfile.SemanticOptions.followUp(passages: followUpLimit, ceiling: followUpCeiling)
        }
        let activeSemanticOptions = followsUp ? followUpSemantic : profile.semantic
        let (retrieval, usedSemantic) = try await retrieve(
            question: question,
            source: source,
            boundary: boundary,
            limit: retrievalLimit,
            allowsFastPath: Self.usesKinshipFastPath && !followsUp,
            recencyPassages: followsUp ? 0 : profile.recencyPassages,
            semanticOptions: activeSemanticOptions,
        )

        switch retrieval {
        // Two ways the answer is "not yet", and both are settled here rather
        // than by the model. Nothing retrieved at all is the obvious one. The
        // other is a question naming somebody the book has not introduced:
        // retrieval happily returns six passages about the *other* words in the
        // question, and the model — asked "Who is the Cheshire Cat?" from the
        // end of Chapter I, handed excerpts containing no cat but Dinah —
        // answered from memory, ten chapters ahead of the reader. Instructions
        // that forbade it twice did not stop it; this does.
        case let .notYet(unmet) where !(followsUp && unmet.isEmpty):
            IssaLog.info("ask answered as not yet revealed", ["unmet": String(unmet.count)])
            // No sources, and never any: nothing was cited, and offering
            // excerpts under "the story hasn't revealed that yet" would be
            // showing the reader proof of an absence.
            continuation.yield(.answered(AskAnswer(
                text: AskAnswerParser.notYetSentinel, citations: [], notYetRevealed: true,
                origin: .withheld,
            )))

        // The book states the answer in so many words, so there is nothing to
        // think about and no `.thinking` phase to show. It is still vetted:
        // the sentence was assembled from the book, but the guard is cheap and
        // an unvetted path is a path somebody will later route around.
        //
        // The evidence is bound rather than dropped, and this is the best
        // citation the feature has: `KinshipExtractor` cites `evidenceIndex + 1`
        // into the very array `EvidenceFinder.ranked` preserved 1:1, so the
        // excerpt shown is provably the sentence the answer was lifted from —
        // which no generated answer can claim.
        case let .answered(answer, evidence):
            let numberedEvidence = Self.numbered(evidence.map(\.passage))
            let final = try await vetted(
                AskAnswerParser.resolving(
                    answer, among: numberedEvidence,
                    priorities: Self.priorities(of: evidence),
                ),
                bookUUID: source.bookUUID, boundary: boundary,
            )
            if !final.notYetRevealed, let thread {
                thread.markSeeded()
                shown.merge(numberedEvidence) { _, latest in latest }
                lastExchange = (sanitised, final.text)
                seededExchange = (sanitised, final.text, evidence)
            }
            continuation.yield(.answered(final))

        case .notYet, .evidence:
            let rawRanked: [PassageRanker.Ranked] = if case let .evidence(found, _) = retrieval {
                found
            } else {
                []
            }
            var ranked = rawRanked
            let volumeOrder: (String) -> Int = { [scope] uuid in
                scope?.volumeOrder(for: uuid) ?? 0
            }
            if isContinuation, let prior = lastExchange {
                let contextual = AskFollowUp.contextualQuery(question: sanitised, after: prior)
                if contextual != sanitised {
                    let ctxRetrieval = try await retrieve(
                        question: contextual,
                        source: source,
                        boundary: boundary,
                        limit: followUpLimit,
                        allowsFastPath: false,
                        recencyPassages: 0,
                        semanticOptions: followUpSemantic,
                    ).retrieval
                    if case let .evidence(ctxFound, _) = ctxRetrieval, !ctxFound.isEmpty {
                        ranked = AskFollowUp.mergingRanked(
                            primary: ctxFound, secondary: rawRanked, volumeOrder: volumeOrder,
                        )
                    }
                }
            }
            let seeded = seededExchange
            let activeScrubber = profile.scrubsBookIdentity
                ? (scrubber ?? BookIdentityScrubber(package: source.package))
                : nil
            let matchingPrior = followsUp && seeded == nil
                ? AskFollowUp.matchingPriorOrdinals(for: ranked, in: shown, limit: 4)
                : []
            let priorMatchNote: String? = if let seeded {
                "Earlier in this conversation:\nQuestion: \(seeded.question)\nAnswer: \(activeScrubber?.scrub(seeded.answer) ?? seeded.answer)"
            } else if matchingPrior.isEmpty {
                nil
            } else {
                "Earlier excerpts that also match this question: \(matchingPrior.map(String.init).joined(separator: ", "))."
            }
            let candidates: [PassageRanker.Ranked]
            if followsUp {
                let fresh = AskFollowUp.unseen(ranked, excluding: shown)
                let cap = isContinuation ? (matchingPrior.isEmpty ? 8 : 6) : 16
                let pickedFresh = PassageRanker.best(fresh, count: cap)
                candidates = if let seeded {
                    AskFollowUp.mergingRanked(
                        primary: PassageRanker.best(seeded.evidence, count: 4),
                        secondary: pickedFresh,
                        volumeOrder: volumeOrder,
                    )
                } else {
                    pickedFresh
                }
            } else {
                candidates = ranked
            }
            try Task.checkCancellation()
            continuation.yield(.phase(.thinking))
            var options = generationOptions(
                question: sanitised, bookUUID: source.bookUUID, boundary: boundary,
            )
            options.thread = thread
            let render: AskPromptBuilder.Render = if let activeScrubber {
                { activeScrubber.scrub($0.displayText) }
            } else {
                { $0.displayText }
            }
            var generated: (answer: AskAnswer, shown: [Int: Passage])?
            // Everything read so far, for a profile that sends it — used on
            // the first question when semantic spans are off or catching up
            // mid-book so fallback matches upstream 100%. Skip when answering a
            // previous-book recap (whose evidence lives strictly in Book N-1).
            let isEarlierBookRecap: Bool = if case .evidence(_, .recap) = retrieval {
                candidates.contains { !$0.passage.bookUUID.isEmpty && $0.passage.bookUUID != source.bookUUID }
            } else {
                false
            }
            if !followsUp, !usedSemantic, !isEarlierBookRecap, profile.shape == .everythingRead {
                do {
                    generated = try await generateEverythingRead(
                        question: sanitised, ranked: candidates, options: options, source: source,
                        boundary: boundary, render: render, into: continuation,
                    )
                } catch let failure as AskFailure where failure == .tooMuchContext {
                    // The window was smaller than the estimate said. The
                    // passages shape fits where this did not.
                    IssaLog.info("ask everything read did not fit; asking with passages")
                }
            }
            if generated == nil {
                let ceilingOverride: Int? = if followsUp {
                    followUpCeiling
                } else {
                    usedSemantic ? profile.semantic?.passageCeiling : nil
                }
                let firstOrdinal = (!followsUp || seeded != nil) ? 1 : (shown.keys.max() ?? 0) + 1
                generated = try await generate(
                    question: sanitised, ranked: candidates, options: options,
                    bookUUID: source.bookUUID, boundary: boundary, render: render,
                    passageCeilingOverride: ceilingOverride,
                    numberingFrom: firstOrdinal,
                    priorShown: (!followsUp || seeded != nil) ? [:] : shown,
                    followsUp: followsUp,
                    priorMatchNote: priorMatchNote,
                    into: continuation,
                )
            }
            try Task.checkCancellation()
            let final = try await vetted(generated!.answer, bookUUID: source.bookUUID, boundary: boundary)
            try Task.checkCancellation()
            if final.notYetRevealed {
                thread?.drop()
            } else if let thread {
                thread.keep()
                if seeded != nil {
                    shown = generated!.shown
                    seededExchange = nil
                } else {
                    shown.merge(generated!.shown) { _, latest in latest }
                }
                lastExchange = (sanitised, final.text)
                if let committed = thread.committedTokens,
                   !AskFollowUp.canContinue(
                       committedTokens: committed,
                       contextSize: model.contextSize,
                       responseTokens: profile.responseTokens,
                   ) {
                    thread.markFull()
                }
            }
            continuation.yield(.answered(final))
        }
    }

    private func retrieve(
        question: String,
        source: BookSource,
        boundary: ReadingBoundary,
        limit: Int,
        allowsFastPath: Bool,
        recencyPassages: Int,
        semanticOptions: AskProfile.SemanticOptions?,
    ) async throws -> (retrieval: AskRetriever.Retrieval, usedSemantic: Bool) {
        if let scope, scope.isSeries {
            let seriesRetriever = SeriesRetriever(
                store: store, scope: scope, recencyPassages: recencyPassages,
            )
            return try await seriesRetriever.retrieveWithSemantic(
                question: question,
                limit: limit,
                embedder: embedder,
                semanticOptions: semanticOptions,
            )
        }
        let retriever = AskRetriever(
            store: store, bookUUID: source.bookUUID, boundary: boundary,
            allowsFastPath: allowsFastPath, recencyPassages: recencyPassages,
        )
        let semanticRetriever = embedder.map {
            SemanticRetriever(
                store: store, bookUUID: source.bookUUID, boundary: boundary, embedder: $0,
            )
        }
        return try await retriever.retrieveWithSemantic(
            question: question,
            limit: limit,
            semanticRetriever: semanticRetriever,
            semanticOptions: semanticOptions,
        )
    }

    private var activeInstructions: String {
        scope?.isSeries == true
            ? profile.instructions + AskPromptBuilder.seriesInstructionsAddendum
            : profile.instructions
    }

    private var seriesContextNote: String? {
        guard let scope, scope.isSeries, let currentNumber = scope.current.bookNumber else { return nil }
        let earlierNumbers = scope.earlier.compactMap(\.bookNumber)
        guard !earlierNumbers.isEmpty else { return nil }
        return AskPromptBuilder.seriesContextLine(
            currentNumber: currentNumber,
            earlierNumbers: earlierNumbers,
            missingNumbers: scope.missingNumbers,
        )
    }

    private var hasSeriesSearchTool: Bool {
        scope?.isSeries == true && !tools.isEmpty
    }

    private func seriesReminder(base: String?) -> String? {
        guard hasSeriesSearchTool else { return base }
        guard let base else { return AskPromptBuilder.seriesSearchNote }
        return base + " " + AskPromptBuilder.seriesSearchNote
    }

    private func updateToolScopes(to effectiveScope: AskScope?) {
        for tool in tools {
            if let bookTool = tool as? BookSearchTool {
                bookTool.setScope(effectiveScope)
            }
            #if canImport(FoundationModels) && !os(tvOS)
            if let systemTool = tool as? SearchBookTool {
                systemTool.setScope(effectiveScope)
            }
            #endif
        }
    }

    private var bookLabeler: AskPromptBuilder.BookLabel {
        guard let scope, scope.isSeries else { return { _ in nil } }
        return { passage in scope.bookLabel(for: passage) }
    }

    private func unmetInScope(
        _ words: [String], bookUUID: String, boundary: ReadingBoundary,
    ) async throws -> [String] {
        if let scope, scope.isSeries {
            return try await store.unmetWords(words, in: scope)
        }
        return try await store.unmetWords(words, in: bookUUID, before: boundary)
    }

    /// Asks with everything before the reader's place, from the first chapter
    /// on — `BookIdentityScrubber.storyStart` — oldest dropped to fit.
    ///
    /// Through the same bounded read every other retrieval uses
    /// (`recapPassages`, with no limit worth the name), so the boundary is the
    /// same SQL clause and the straddling passage is cut the same way.
    private func generateEverythingRead(
        question: String,
        ranked: [PassageRanker.Ranked],
        options: AskGenerationOptions,
        source: BookSource,
        boundary: ReadingBoundary,
        render: AskPromptBuilder.Render,
        into continuation: AsyncThrowingStream<AskEvent, any Error>.Continuation,
    ) async throws -> (answer: AskAnswer, shown: [Int: Passage]) {
        let start = (scrubber ?? BookIdentityScrubber(package: source.package)).storyStart
        let read = try await store.recapPassages(
            in: source.bookUUID, before: boundary, limit: Self.everythingReadLimit,
        )
        .map(\.passage)
        .filter { $0.spineIndex >= start }
        let earlierRanked: [PassageRanker.Ranked] = if let scope, scope.isSeries {
            ranked.filter { scope.isEarlierBook($0.passage) }
        } else {
            []
        }
        let instructions = activeInstructions
        let contextNote = seriesContextNote
        let seriesNote: String? = hasSeriesSearchTool ? AskPromptBuilder.seriesSearchNote : nil
        let bookLabel = bookLabeler
        return try await turnstile.withTurn { () async throws -> (answer: AskAnswer, shown: [Int: Passage]) in
            try Task.checkCancellation()
            // The budget is the model's whole window, in the model's own
            // tokens, less room for the answer and its thinking; a profile
            // may ask for less (the study's smaller budgets). The builder
            // packs from the cheap estimate, scaled to the provider's
            // tokeniser; a large prompt is then counted by the provider
            // itself and, only if it would not fit, cut further.
            //
            // Room for the searches the model may make when the book does not
            // fit — each result, and the thinking sent back with each turn —
            // or the turn after a search overflows the window it was asked to
            // search because of.
            let searches = self.tools.map(\.callLimit).max() ?? 0
            let searchRoom = searches * (
                Int(Double(BookSearchTool.providerSizing.tokens) * self.model.tokenScale) + Self.thinkingPerTurn
            )
            let window = self.model.contextSize - self.profile.responseTokens - AskPromptBuilder.Budget.margin * 8
                - searchRoom
            let ceiling = min(self.profile.everythingReadCeiling, window)
            var scale = self.model.tokenScale
            func build(_ tokens: Int) -> AskPromptBuilder.Built {
                AskPromptBuilder.buildEverythingRead(
                    question: question,
                    passages: read,
                    earlierRanked: earlierRanked,
                    ceiling: Int(Double(tokens) / scale),
                    contextSize: Int(Double(self.model.contextSize) / scale),
                    instructions: instructions,
                    responseTokens: self.profile.responseTokens,
                    finishedBefore: boundary.spineIndex,
                    style: self.profile.promptStyle,
                    reminder: self.profile.reminder,
                    cutNote: self.tools.isEmpty ? nil : AskPromptBuilder.cutNote,
                    seriesSearchNote: seriesNote,
                    contextNote: contextNote,
                    bookLabel: bookLabel,
                    render: render,
                )
            }
            var built = build(ceiling)
            if Double(built.promptTokens) * scale > Double(Self.countAbove) {
                for _ in 0..<2 {
                    guard let counted = await self.model.exactTokenCount(
                        instructions: instructions, prompt: built.prompt, tools: self.tools,
                    ), counted > ceiling else { break }
                    // Over by the provider's count. Its count is the truth
                    // about this book's tokens, so the ratio it shows replaces
                    // the assumed one, and the book is packed again a little
                    // under the window.
                    scale = Double(counted) / Double(max(built.promptTokens, 1))
                    built = build(Int(Double(ceiling) * 0.97))
                }
            }
            IssaLog.info("ask everything read", [
                "passages": String(built.passages.count), "dropped": String(built.dropped),
                "tokens": String(Int(Double(built.promptTokens) * scale)),
            ])
            // The search is offered whenever the profile has it. When the
            // book did not fit, the prompt says the beginning was left out
            // and to search it before saying the story hasn't revealed
            // something — a reader asked how something at the start of a
            // long book came about, and the model, shown only its later
            // part, could only say it hadn't.
            let tools = self.tools
            for tool in tools {
                await tool.beginGeneration(numberingFrom: built.passages.count + 1)
            }
            var cached = options
            cached.cacheablePrefix = built.cacheablePrefix
            let answer = try await self.stream(
                built, options: cached, bookUUID: source.bookUUID, boundary: boundary,
                tools: tools, into: continuation,
            )
            var shown = Self.numbered(built.passages)
            for tool in tools {
                shown.merge(await tool.passagesShown()) { _, fromTool in fromTool }
            }
            let resolved = AskAnswerParser.resolving(
                answer, among: shown, priorities: Self.priorities(of: ranked),
            )
            return (resolved, shown)
        }
    }

    /// Every passage of a book, as far as a bounded read is concerned. A
    /// million passages is a hundred million words.
    static let everythingReadLimit = 1_000_000

    /// Above this many of the model's tokens, the prompt is counted by the
    /// provider itself before it is sent: below it the estimate's error
    /// cannot reach a million-token window.
    static let countAbove = 200_000
    /// What a provider's thinking in one tool turn is allowed for, when it is
    /// sent back with the next.
    static let thinkingPerTurn = 4_000

    /// Whether "Who is X's brother?" may be answered from the book's own
    /// sentence without a model call.
    ///
    /// A constant rather than a constructor argument because it is a kill
    /// switch, not a choice: if the table ever answers something it should have
    /// declined, this is the one line that turns it off, and every question
    /// goes back to the model with the same sentences in front of it.
    static let usesKinshipFastPath = true

    /// Whether the model may sample rather than take the likeliest token.
    ///
    /// A kill switch in the same spirit as the one above, and false until a
    /// measurement says otherwise. Greedy is what makes two identical asks
    /// identical, so this is not a knob to turn on a hunch — it is turned on by
    /// a scored replication or not at all. `seed` below is what keeps the
    /// promise when it is turned on.
    ///
    /// `public` only because it is the default of a public initialiser
    /// parameter, and a default nobody outside the module can name is not one
    /// they can reason about.
    public static let usesNucleusSampling = false
    static let nucleusThreshold = 0.9
    static let nucleusTemperature = 0.3

    /// The seed that makes a sampled answer repeatable.
    ///
    /// The question, the book, and the place in it — exactly the three things
    /// that make two asks "the same ask" to a reader. Turn back a chapter and
    /// ask again and the seed changes, which is right, because the excerpts
    /// changed too.
    ///
    /// `spineIndex` and `charOffset` and nothing else off the boundary: how the
    /// boundary came to be fixed is not where it is, and two boundaries at the
    /// same offset retrieve the same excerpts.
    ///
    /// Separated by a byte that appears in no question and no uuid, or
    /// ("ab", "c") and ("a", "bc") would seed the same.
    static func seed(
        question: String, bookUUID: String, boundary: ReadingBoundary,
    ) -> UInt64 {
        FNV1a.hash(
            "\(question)\u{1}\(bookUUID)\u{1}\(boundary.spineIndex)\u{1}\(boundary.charOffset)",
        )
    }

    /// What the model is asked to do with its sampler, for this one question.
    ///
    /// An instance method, reading this engine's own flag: as a static it read
    /// the constant directly, so nothing could construct an engine that samples
    /// and the branch below had no caller in any test. `nonisolated` because it
    /// touches one immutable stored property and the actor's state has nothing
    /// to say about it.
    nonisolated func generationOptions(
        question: String, bookUUID: String, boundary: ReadingBoundary,
    ) -> AskGenerationOptions {
        guard usesNucleusSampling else {
            return AskGenerationOptions(
                maximumResponseTokens: profile.responseTokens,
                reasoning: profile.reasoning,
            )
        }
        return AskGenerationOptions(
            maximumResponseTokens: profile.responseTokens,
            temperature: Self.nucleusTemperature,
            sampling: .nucleus(
                probabilityThreshold: Self.nucleusThreshold,
                seed: Self.seed(question: question, bookUUID: bookUUID, boundary: boundary),
            ),
            reasoning: profile.reasoning,
        )
    }

    /// Excerpts by the ordinal they were numbered with, starting from
    /// `firstOrdinal` (one-based by default).
    ///
    /// The one place the numbering convention is written down: the prompt
    /// builder numbers its passages from `firstOrdinal`, `KinshipExtractor`
    /// cites into its evidence array from 1, and a citation is only resolvable
    /// because both count from the same place.
    static func numbered(_ passages: [Passage], startingAt firstOrdinal: Int = 1) -> [Int: Passage] {
        Dictionary(uniqueKeysWithValues: passages.enumerated().map { ($0.offset + firstOrdinal, $0.element) })
    }

    /// Each excerpt's place in the ranker's sort, for the sources row to pick
    /// the strongest three with.
    ///
    /// Keyed by passage rather than by ordinal, because the ordinal belongs to
    /// the prompt's numbering — which the `searchBook` tool continues — while
    /// the priority belongs to the passage that was ranked. `uniquingKeysWith:
    /// min`: the kinship path can rank one passage twice, once as the window
    /// holding the kin sentence and once as context, and the better of the two
    /// is the one that describes it.
    static func priorities(of ranked: [PassageRanker.Ranked]) -> [Passage: Int] {
        Dictionary(ranked.map { ($0.passage, $0.priority) }, uniquingKeysWith: min)
    }

    // MARK: - Vetting the answer

    /// The output side of the question-side guard above.
    ///
    /// The question-side guard catches "Who is the Cheshire Cat?" because the
    /// name is in the question. It cannot catch the other half of the same
    /// defect: a question whose own words are all met — "What does Alice meet in
    /// the wood?" — retrieves six perfectly bounded passages, and the model
    /// answers with a character from ten chapters ahead anyway, because it has
    /// read the book. Retrieval was never the leak; the model's memory is. So
    /// the answer is held to the same test the question is: every name in it
    /// must be a name the book has already used.
    ///
    /// **Nothing is exempt for being in the question.** Words already in the
    /// question used to be, on the premise that the question-side guard had
    /// ruled on them — but that guard never probed a recap-shaped question, a
    /// second sentence or a name in lower case, so "What has happened to the
    /// Cheshire Cat?", "Who is Alice? Does she ever meet the Cheshire Cat?" and
    /// "who is the cheshire cat?" each let the model's from-memory answer about
    /// the Cat through both guards (R-04). A word the question side did probe
    /// and found met is met here too, so exempting it saved one indexed lookup;
    /// a word it did not probe is exactly the hole. A word that merely begins
    /// a sentence is exempt only when it is a function word — see
    /// `unvettedNames`.
    ///
    /// The sources are deliberately **not** filtered. Every one of them is book
    /// text the reader has already passed: an excerpt exists only because
    /// `AskIndexStore` returned it from a query bounded by `boundary`, so a
    /// second check here would be a check on something true by construction —
    /// and one that could only ever go wrong by dropping honest evidence.
    private func vetted(
        _ answer: AskAnswer, bookUUID: String, boundary: ReadingBoundary,
    ) async throws -> AskAnswer {
        guard !answer.notYetRevealed else { return answer }
        let candidates = Self.unvettedNames(in: answer.text)
        guard !candidates.isEmpty else { return answer }
        let unmet = try await unmetInScope(candidates, bookUUID: bookUUID, boundary: boundary)
        guard !unmet.isEmpty else { return answer }

        // Never the words themselves: an unmet name is a spoiler, and the log
        // is exported by the reader and pasted into an email.
        IssaLog.info("ask answered as not yet revealed", ["unmetInAnswer": String(unmet.count)])
        // A fresh answer, so the refused one's sources go with its prose. The
        // reader is being told the story has not revealed this; excerpts under
        // that sentence would be the evidence for an answer they are not being
        // given.
        return AskAnswer(
            text: AskAnswerParser.notYetSentinel, citations: [], notYetRevealed: true,
            origin: .withheld,
        )
    }

    /// Capitalised words in an answer that a sentence did not have to
    /// capitalise.
    ///
    /// Deliberately the same crude test as `QueryTerms.nameCandidates`, and for
    /// the same reason: the names readers get spoiled by are invented ones no
    /// general-purpose tagger knows. Over-catching costs a "the story hasn't
    /// revealed that yet" for an answer that was fine; under-catching costs the
    /// one promise the feature makes.
    ///
    /// This once exempted **every** word that opened a sentence, on the true
    /// premise that "Alice went home" and "Rome fell" cannot be told apart
    /// without a tagger. The conclusion drawn from it was wrong. Every sentence
    /// starts with a capital, so exempting them all exempted the spoiler:
    /// `unvettedNames(in: "Aldric dies. Ryn escapes.")` returned `[]`, and
    /// both names went to the reader. So did
    /// "Bilbo found the ring in the dark." — a headline spoiler is very often
    /// the first word.
    ///
    /// The extractor does not need to be right, it needs to be generous, and
    /// `AskIndexStore.unmetWords` arbitrates per book: over-catching is only
    /// expensive when the over-caught word is absent from the part the reader
    /// has read, and that is exactly the question the index answers.
    ///
    /// **Not `NLTagger`.** The only safe use of it here is as a positive
    /// exemption — "the tagger says this is a place" — which opens a hole
    /// precisely where place names are the spoiler: "Mordor lies to the east."
    /// Using its silence to exempt is worse still, because invented names are
    /// what it misses and invented names are what readers get spoiled by.
    static func unvettedNames(in answer: String) -> [String] {
        var candidates: Set<String> = []
        // The first word of the answer opens a sentence like any other.
        var opensSentence = true

        // Split whitespace tokens on unspaced word-joining punctuation
        // (`—`, `–`, `―`, `/`) without setting `opensSentence = true`, so
        // `"friend—Aldric"` and `"judge/Aldric"` are vetted while preserving
        // Benjamin's `"The note said: Aldric is alive."` invariant.
        let words = answer.split(whereSeparator: \.isWhitespace).flatMap { chunk in
            chunk.split(whereSeparator: { Self.answerWordJoiners.contains($0) })
        }

        for word in words {
            // Closing marks first: `said "Hello."` ends a sentence, and its
            // last character is a quotation mark.
            let closed = String(word).trimmingCharacters(in: Self.closingMarks)
            let bare = String(word).trimmingCharacters(in: CharacterSet.letters.inverted)
            let endsSentence = Self.endsSentence(closed, bare: bare)
            defer { opensSentence = endsSentence }

            guard let initial = bare.first else { continue }
            if initial.isUppercase {
                guard bare.count > 2,
                      !QueryTerms.capitalisedNonNames.contains(bare.lowercased())
                else { continue }
                // The exemption is conditional. A word that opens a sentence is
                // exempt only when it is a closed-class function word, because
                // those are the words a sentence capitalises for grammar rather
                // than for a person. No special case for the first word of the
                // answer: "Aldric dies." puts the spoiler there. Normalise via
                // `tokens(in:)` too so curly-apostrophe contractions ("It’s",
                // "There’s") match `sentenceOpeners` identically to straight `'`.
                let parts = QueryTerms.tokens(in: bare)
                if opensSentence,
                   QueryTerms.sentenceOpeners.contains(bare.lowercased())
                   || (parts.count == 1 && QueryTerms.sentenceOpeners.contains(parts[0])) {
                    continue
                }
                // Possessive-stripped, so "Dask's" is checked against the index as
                // `dask` — the word the book actually contains.
                for token in QueryTerms.tokens(in: bare).map(QueryTerms.strippingPossessive)
                    where token.count > 2 {
                    candidates.insert(token)
                }
            } else {
                // Lower-case prefix attached to a capitalised name
                // ("half-Aldric", "anti-Voldemort"): vet the capitalised tail.
                for token in QueryTerms.lowerCapHyphenCandidates(in: bare) where token.count > 2 {
                    candidates.insert(token)
                }
            }
        }
        return candidates.sorted()
    }

    private static let answerWordJoiners: Set<Character> = ["—", "–", "―", "/"]

    /// Whether this word closes a sentence, so the next one opens one.
    ///
    /// An honorific does not, even though it ends in a full stop. "She met Mr.
    /// Darcy at the ball." exempted Darcy outright: `Mr.` looked like the end
    /// of a sentence, so every name after an honorific opened one. Reusing
    /// `NameFinder.honorifics` keeps one list — the same one that stops "Mr.
    /// Rabbit" and "Rabbit" being counted as two people. A sentence that
    /// genuinely ends on an honorific loses the exemption for the word after
    /// it, which is the conservative direction.
    static func endsSentence(_ closed: String, bare: String) -> Bool {
        guard let last = closed.last, sentenceEnders.contains(last) else { return false }
        return !NameFinder.honorifics.contains(bare.lowercased())
    }

    /// No colon and no semicolon: both introduce a continuation rather than
    /// close a sentence, and while they were here `The note said: Aldric is
    /// alive.` exempted the name the note was about.
    static let sentenceEnders: Set<Character> = [".", "!", "?"]
    /// Quotation marks and brackets, which sit outside the full stop.
    static let closingMarks = CharacterSet(charactersIn: "\"'”’)]}»›")

    // MARK: - Generation

    /// Streams an answer, shrinking the prompt if the window says no.
    ///
    /// The retries are the plan's: all the passages, then half, then two. A
    /// 4,096-token window measured with the model's own tokeniser should not
    /// overflow at all, but `tokenCount` is not free on a phone and the builder
    /// estimates first — so the overflow that does happen is the estimate being
    /// wrong, and halving is the cheapest way to be certainly right.
    ///
    /// The turn is taken here rather than around the whole question, and it
    /// covers all three attempts. Around the question it queued work that never
    /// reaches the model at all: `.notYet` and the kinship fast path answer
    /// from SQL in milliseconds and still waited behind another book's
    /// twenty-second generation. Re-acquiring per attempt would be worse than
    /// either — another question could take the turn in the middle of a retry.
    private func generate(
        question: String,
        ranked: [PassageRanker.Ranked],
        options: AskGenerationOptions,
        bookUUID: String,
        boundary: ReadingBoundary,
        render: @escaping AskPromptBuilder.Render = { $0.displayText },
        passageCeilingOverride: Int? = nil,
        numberingFrom firstOrdinal: Int = 1,
        priorShown: [Int: Passage] = [:],
        followsUp: Bool = false,
        priorMatchNote: String? = nil,
        into continuation: AsyncThrowingStream<AskEvent, any Error>.Continuation,
    ) async throws -> (answer: AskAnswer, shown: [Int: Passage]) {
        let activeCeiling = passageCeilingOverride ?? self.profile.passageCeiling
        let activeReminder: String? = if followsUp {
            AskPromptBuilder.followUpReminder
        } else {
            seriesReminder(base: self.profile.reminder)
        }
        let instructions = activeInstructions
        let contextNote = followsUp ? nil : seriesContextNote
        let bookLabel = bookLabeler
        return try await turnstile.withTurn { () async throws -> (answer: AskAnswer, shown: [Int: Passage]) in
            var lastFailure = AskFailure.tooMuchContext
            // Single-turn asks (4K on-device / 32K cloud) keep shrinking
            // retries when the initial estimate overshoots; follow-ups never
            // silently degrade retrieval quality — they run at full quality or
            // stop cleanly as `.tooMuchContext`.
            let plans = followsUp ? [ranked] : Self.attempts(for: ranked)
            for attempt in plans {
                try Task.checkCancellation()
                let built = await AskPromptBuilder.build(
                    question: question,
                    ranked: attempt,
                    contextSize: self.model.contextSize,
                    hasTool: !self.tools.isEmpty,
                    instructions: instructions,
                    passageCeiling: activeCeiling,
                    responseTokens: self.profile.responseTokens,
                    render: render,
                    style: self.profile.promptStyle,
                    reminder: activeReminder,
                    numberingFrom: firstOrdinal,
                    priorMatchNote: priorMatchNote,
                    contextNote: contextNote,
                    bookLabel: bookLabel,
                    tokenCount: { [model = self.model] text in
                        try await model.tokenCount(for: text)
                    },
                )
                if followsUp {
                    let priorTokens = self.thread?.committedTokens
                        ?? Int(Double(self.thread?.items?.count ?? 0)
                            / AskPromptBuilder.Budget.charactersPerToken)
                    let addedTokens = Int((Double(built.promptTokens) * self.model.tokenScale).rounded(.up))
                    if !AskFollowUp.fitsPreflight(
                        priorTokens: priorTokens,
                        addedTokens: addedTokens,
                        contextSize: self.model.contextSize,
                        responseTokens: self.profile.responseTokens,
                    ) {
                        self.thread?.markFull()
                        IssaLog.info("ask follow-up reached context limit preflight", [
                            "priorTokens": String(priorTokens),
                            "addedTokens": String(addedTokens),
                            "contextSize": String(self.model.contextSize),
                        ])
                        throw AskFailure.tooMuchContext
                    }
                }
                let nextOrdinal = firstOrdinal + built.passages.count
                for tool in self.tools {
                    if followsUp {
                        await tool.beginGeneration(
                            numberingFrom: nextOrdinal,
                            excluding: Array(priorShown.values) + built.passages,
                        )
                    } else {
                        await tool.beginGeneration(numberingFrom: nextOrdinal)
                    }
                }

                do {
                    let answer = try await self.stream(
                        built, options: options, bookUUID: bookUUID, boundary: boundary,
                        into: continuation,
                    )
                    // Resolved here, inside the attempt that survived: the retry
                    // loop means the prompt whose numbering the citations refer
                    // to is whichever one did not throw `.tooMuchContext`, and
                    // the two before it were built from more passages.
                    var turnShown = Self.numbered(built.passages, startingAt: firstOrdinal)
                    for tool in self.tools {
                        // The tool's excerpts continue the prompt's numbering,
                        // so they never collide; merged last regardless, because
                        // a collision would mean the tool numbered over the
                        // prompt and the tool's copy is what the model saw last.
                        turnShown.merge(await tool.passagesShown()) { _, fromTool in fromTool }
                    }
                    let allShown = priorShown.merging(turnShown) { _, latest in latest }
                    // From this attempt's ranking, not the whole retrieval: the
                    // numbering the citations refer to is this prompt's, and a
                    // passage the retry dropped is not in it to be shown.
                    let resolved = AskAnswerParser.resolving(
                        answer, among: allShown, priorities: Self.priorities(of: attempt),
                    )
                    return (resolved, turnShown)
                } catch let failure as AskFailure where failure == .tooMuchContext {
                    lastFailure = failure
                    IssaLog.info("ask prompt too large", [
                        "passages": String(built.passages.count),
                    ])
                    if followsUp {
                        self.thread?.markFull()
                        throw failure
                    }
                    continue
                }
            }
            throw lastFailure
        }
    }

    /// All of them, then the best half, then the best two — strictly
    /// decreasing, and each attempt a subset of the one before it.
    ///
    /// A step that is not smaller than the one before it would fail in exactly
    /// the same way and cost the reader another five seconds to be told so.
    ///
    /// The best rather than the first: this took a `prefix`, and `ranked`
    /// arrives in book order, so a retry threw away the end of what the reader
    /// had read and kept the opening they remember perfectly well.
    static func attempts(for ranked: [PassageRanker.Ranked]) -> [[PassageRanker.Ranked]] {
        guard !ranked.isEmpty else { return [ranked] }
        var sizes: [Int] = []
        for size in [ranked.count, ranked.count / 2, 2] where size >= 1 {
            if let last = sizes.last, size >= last { continue }
            sizes.append(size)
        }
        return sizes.map { PassageRanker.best(ranked, count: $0) }
    }

    /// Streams one attempt, drawing only what has been vetted.
    ///
    /// Every snapshot used to go to the sheet as it arrived, and the vetting
    /// ran once the stream had ended — so a hedge the vetting then refused,
    /// "The story hasn't revealed that yet. However, Alice is later guided by
    /// the Cheshire Cat…", had been read word by word, seconds before it was
    /// replaced (R-16). Now a partial is the answer so far cut back to its last
    /// whole word, put through the same test the finished answer gets: every
    /// name in it must be one the book has used before the boundary. The first
    /// partial that names one it has not stops the drawing for the rest of the
    /// attempt — the sheet keeps the last vetted words, and the finished answer
    /// is then refused whole by `vetted` exactly as before.
    ///
    /// Streaming survives: a safe answer still arrives a word at a time, one
    /// token behind the model, and each name costs one indexed lookup the first
    /// time it appears and nothing after. Whole words only, because a name is
    /// not a name until it is finished — "Du" is too short to probe and "Ali"
    /// is not a word the book uses, so a cut mid-word would either show the
    /// first letters of a spoiler or hold back a met name.
    private func stream(
        _ built: AskPromptBuilder.Built,
        options: AskGenerationOptions,
        bookUUID: String,
        boundary: ReadingBoundary,
        tools streamTools: [any AskTool]? = nil,
        into continuation: AsyncThrowingStream<AskEvent, any Error>.Continuation,
    ) async throws -> AskAnswer {
        var raw = ""
        var shown = ""
        var hasAnswered = false
        // Names already probed and met, so a name repeated in every snapshot
        // is looked up once; and whether an unmet one has stopped the drawing.
        var met: Set<String> = []
        var isHeld = false
        let snapshots = model.answer(
            instructions: activeInstructions,
            prompt: built.prompt,
            tools: streamTools ?? tools,
            options: options,
        )
        for try await snapshot in snapshots {
            // Per snapshot: the reader who taps Cancel expects the words to
            // stop arriving, not to finish and then be thrown away.
            try Task.checkCancellation()
            // Each snapshot is the answer so far — the shape `streamResponse`
            // documents, `ScriptedAnswerModel` mirrors, and every live probe of
            // the 27 model has shown — so it replaces what came before.
            //
            // This once appended a snapshot that did not start with the text
            // before it, on the theory that a tool round trip could restart the
            // stream as a fresh segment. No stream was ever seen doing that, and
            // the guess cost more than it bought. `hasPrefix` compares
            // `Character`s, so a snapshot whose next token extended the last
            // grapheme — a combining accent, an emoji modifier, the second half
            // of a flag — did not count as carrying the old text, and the whole
            // answer was appended to itself; a snapshot equal to a prefix of the
            // old one was dropped outright. A non-cumulative snapshot is logged,
            // by length and never by text, so the next one is evidence rather
            // than a theory.
            if !snapshot.unicodeScalars.starts(with: raw.unicodeScalars) {
                IssaLog.info("ask snapshot was not cumulative", [
                    "previousLength": String(raw.utf16.count),
                    "snapshotLength": String(snapshot.utf16.count),
                ])
            }
            raw = snapshot
            guard !isHeld else { continue }
            let visible = AskAnswerParser.visible(Self.wholeWords(raw))
            guard visible != shown else { continue }
            let unprobed = Self.unvettedNames(in: visible).filter { !met.contains($0) }
            if !unprobed.isEmpty {
                let unmet = try await unmetInScope(unprobed, bookUUID: bookUUID, boundary: boundary)
                guard unmet.isEmpty else {
                    // Never the words: an unmet name is a spoiler, and the log
                    // is exported by the reader and pasted into an email.
                    IssaLog.info("ask held a streamed answer back", ["unmet": String(unmet.count)])
                    isHeld = true
                    continue
                }
                met.formUnion(unprobed)
            }
            shown = visible
            if !hasAnswered, !visible.isEmpty {
                hasAnswered = true
                continuation.yield(.phase(.answering))
            }
            continuation.yield(.partial(visible))
        }
        try Task.checkCancellation()
        let answer = AskAnswerParser.parse(raw)
        // A generation that produced tokens but no prose is a failure, not an
        // answer. Without this the sheet drew the sources under nothing at all,
        // which is how 1.2.0 (41) shipped: a reader saw a question, a blank, and
        // three excerpts. A sentence they can retry is worth more than a card
        // with a hole in it.
        //
        // The shape is logged and never the text: `PRIVACY.md` promises a
        // question and its answer are never written down, and the log is
        // exported by the reader and pasted into an email.
        guard !answer.text.isEmpty else {
            IssaLog.error("ask answer had no prose", [
                "rawLength": String(raw.count),
                "citations": String(answer.citations.count),
            ])
            throw AskFailure.other(AskFailure.couldNotAnswer)
        }
        // Returned rather than yielded: the answer still has to be vetted
        // against the boundary before the reader sees it as final.
        return answer
    }

    /// The answer so far, up to its last whole word.
    ///
    /// A snapshot ends wherever the model's last token did, which is as often
    /// the middle of a word as the end of one; the whitespace after a word
    /// arrives with the next token. Nothing before the first whitespace is
    /// whole, so nothing is shown until there is.
    static func wholeWords(_ raw: String) -> String {
        guard let last = raw.lastIndex(where: \.isWhitespace) else { return "" }
        return String(raw[..<last])
    }

    // MARK: - Failures

    /// The plan's table. Everything the model can say about why it did not
    /// answer has already been turned into an `AskFailure` by whichever model
    /// said it — this is the catch-all for the rest, and it never leaks a
    /// framework error string into the sheet.
    static func failure(for error: any Error) -> AskFailure {
        if let failure = error as? AskFailure { return failure }
        IssaLog.error("ask failed", ["kind": String(describing: type(of: error))])
        return .other("Something went wrong answering that. Try again.")
    }

}
