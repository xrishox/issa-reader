import Foundation
import IssaEPUB
import Testing

@testable import IssaAsk

@Suite("Series Ask retrieval, spoiler guard, and paratext enforcement")
struct SeriesAskTests {
    private static func makeSeriesBooks(in dir: URL) throws -> (book1: BookSource, book2: BookSource) {
        let b1URL = dir.appending(path: "book1.epub")
        let b2URL = dir.appending(path: "book2.epub")

        let filler = String(
            repeating: "The northern sea carried cold spray across the timber deck while the lanterns swung in the wind. ",
            count: 35,
        )
        // Book 1 has four story chapters plus a back-of-book preview of Book 2
        // that mentions Book 2's unread Chapter 2 villain ("Varek") and plot twist!
        try TestEPUB.write(
            to: b1URL,
            title: "The Iron Crown",
            authors: ["Elena Vance"],
            chapters: [
                .init(href: "cover.xhtml", navTitle: "Cover", bodyText: "The Iron Crown"),
                .init(
                    href: "ch1.xhtml",
                    navTitle: "Chapter 1: The Harbor",
                    bodyText: """
                    Kestrel sailed out of Oakhaven at dawn beside her mentor Torin. Torin had been \
                    the captain of the Iron Watch for twenty years before retiring to teach Kestrel \
                    how to read the stars and navigate the northern shoals. Every sailor in Oakhaven \
                    knew Torin by his silver compass and scarred left hand. \(filler)
                    """,
                ),
                .init(
                    href: "ch2.xhtml",
                    navTitle: "Chapter 2: The Storm",
                    bodyText: "Waves broke over the prow as the fleet rounded the granite headland. \(filler)",
                ),
                .init(
                    href: "ch3.xhtml",
                    navTitle: "Chapter 3: The Beacon",
                    bodyText: "Watchfires flickered along the high ridge above the harbor mouth. \(filler)",
                ),
                .init(
                    href: "ch4.xhtml",
                    navTitle: "Chapter 4: The Crossing",
                    bodyText: """
                    At the end of the winter voyage, Torin gave Kestrel the silver compass and stayed \
                    behind to guard the beacon tower at Oakhaven while the fleet escaped through the \
                    ice channel toward the southern coast. \(filler)
                    """,
                ),
                .init(
                    href: "preview.xhtml",
                    navTitle: "Excerpt from The Amber Throne",
                    bodyText: """
                    Read on for an excerpt from the next book in the series, The Amber Throne, \
                    available now! In the shadowed citadel, Lord Varek unlocked the Obsidian Vault \
                    and revealed that he had poisoned High Chancellor Mirella three nights earlier. \
                    Varek laughed as the crimson banners rose over the capital.
                    """,
                ),
            ],
        )

        // Book 2 starts after the crossing; Chapter 1 never mentions Torin, and
        // Chapter 2 (UNREAD past the boundary!) introduces Lord Varek and Mirella.
        try TestEPUB.write(
            to: b2URL,
            title: "The Amber Throne",
            authors: ["Elena Vance"],
            chapters: [
                .init(
                    href: "ch1.xhtml",
                    navTitle: "Chapter 1: Southport",
                    bodyText: """
                    Kestrel stepped onto the stone quay of Southport under a pale autumn sky. \
                    She checked the brass sextant in her coat pocket and asked the harbor master \
                    Bramwell where the council scribes met each morning. Bramwell pointed up the \
                    hill toward the sunlit terrace.
                    """,
                ),
                .init(
                    href: "ch2.xhtml",
                    navTitle: "Chapter 2: The Obsidian Vault",
                    bodyText: """
                    Far inside the shadowed citadel, Lord Varek unlocked the Obsidian Vault and \
                    confessed to poisoning High Chancellor Mirella before seizing the throne.
                    """,
                ),
            ],
        )

        let book1 = try BookSource(bookUUID: "series-book-1", fileURL: b1URL)
        let book2 = try BookSource(bookUUID: "series-book-2", fileURL: b2URL)
        return (book1, book2)
    }

    private static func makeScope(
        book1: BookSource,
        book2: BookSource,
        book2Boundary: ReadingBoundary,
        missingNumbers: [Int] = [],
    ) -> AskScope {
        AskScope(
            current: AskScope.Volume(source: book2, boundary: book2Boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
            missingNumbers: missingNumbers,
        )
    }

    @Test("T1 & T2 & T4: earlier book answered, future Book 2 character refused, and Book 1 back-preview strictly hidden even when toggle is OFF")
    func spoilerGuaranteesHoldEvenWithToggleOff() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)

        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let rawScope = Self.makeScope(book1: book1, book2: book2, book2Boundary: boundary)

        // Structural fail-closed check: before `guardingEarlierVolumes`, Book 1
        // has `extraHiddenSpines == nil` and MUST NOT leak or mark names met!
        let unguardedUnmet = try await store.unmetWords(["torin"], in: rawScope)
        #expect(unguardedUnmet == ["torin"])

        let scope = try await store.guardingEarlierVolumes(in: rawScope)

        let singleUnmet = try await store.unmetWords(["torin"], in: book2.bookUUID, before: boundary)
        #expect(singleUnmet == ["torin"])
        let seriesUnmet = try await store.unmetWords(["torin"], in: scope)
        #expect(seriesUnmet.isEmpty)

        let previewUnmet = try await store.unmetWords(["varek", "mirella"], in: scope)
        #expect(Set(previewUnmet) == Set(["varek", "mirella"]))

        let retriever = SeriesRetriever(store: store, scope: scope)
        let (previewRetrieval, _) = try await retriever.retrieveWithSemantic(
            question: "Who is Varek?", limit: 10,
        )
        if case let .notYet(unmet) = previewRetrieval {
            #expect(unmet.contains("varek"))
        } else {
            Issue.record("Expected Varek from Book 1 back-preview to be withheld as .notYet")
        }

        let (torinRetrieval, _) = try await retriever.retrieveWithSemantic(
            question: "Who is Torin?", limit: 10,
        )
        if case let .evidence(ranked, _) = torinRetrieval {
            #expect(!ranked.isEmpty)
            #expect(ranked.contains { $0.passage.bookUUID == book1.bookUUID && $0.passage.text.contains("Torin") })
            #expect(!ranked.contains { $0.passage.text.contains("Varek") })
        } else {
            Issue.record("Expected Torin to be retrieved from Book 1")
        }
    }

    @Test("Defense-in-depth: unlabelled Book 2 preview in Book 1 is hidden by mechanical overlap guard even with toggle OFF")
    func unlabelledPreviewCaughtByOverlapGuard() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let filler = String(repeating: "Cold wind swept across the grey granite moorland at twilight. ", count: 30)
        let book2UnreadCh2 = """
        Inside the sunken gallery beneath the glass dome, Admiral Drazek opened the bronze ledger \
        and revealed that Councilor Selene had betrayed the outer garrisons three winters ago. \(filler)
        """
        let b1URL = dir.appending(path: "b1-unlabelled.epub")
        let b2URL = dir.appending(path: "b2-unlabelled.epub")
        // Book 1 has an unlabelled trailing chapter WITH a different banner prefix
        // (`Sneak Peek\nChapter One\n...`) and NO "Excerpt from" nav title!
        try TestEPUB.write(
            to: b1URL,
            title: "First Volume",
            authors: ["Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: "Tamsin guarded the eastern gate. \(filler)"),
                .init(href: "ch2.xhtml", navTitle: "Chapter 2", bodyText: "Tamsin sailed south at dusk. \(filler)"),
                .init(href: "ch3.xhtml", navTitle: "Chapter 3", bodyText: "Tamsin reached the quiet cove. \(filler)"),
                .init(href: "extra.xhtml", navTitle: "Chapter One", bodyText: "Sneak Peek\nChapter One\n\(book2UnreadCh2)"),
            ],
        )
        try TestEPUB.write(
            to: b2URL,
            title: "Second Volume",
            authors: ["Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: "Tamsin walked into the autumn market alone. \(filler)"),
                .init(href: "ch2.xhtml", navTitle: "Chapter 2", bodyText: book2UnreadCh2),
            ],
        )
        let book1 = try BookSource(bookUUID: "overlap-b1", fileURL: b1URL)
        let book2 = try BookSource(bookUUID: "overlap-b2", fileURL: b2URL)

        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = try await store.guardingEarlierVolumes(in: AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
        ))

        // Drazek and Selene exist in Book 1's unlabelled final spine AND Book 2's unread Chapter 2:
        // mechanical overlap guard MUST hide them!
        let unmet = try await store.unmetWords(["drazek", "selene"], in: scope)
        #expect(Set(unmet) == Set(["drazek", "selene"]))
    }

    @Test("Defense-in-depth: multi-chapter back preview (5 chapters after About the Author) is tail-cut on earlier volumes")
    func multiChapterBackPreviewTailCut() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let filler = String(repeating: "Lantern light trembled over the wet cobblestone quay. ", count: 35)
        let b1URL = dir.appending(path: "b1-long-preview.epub")
        let b2URL = dir.appending(path: "b2-stub.epub")
        try TestEPUB.write(
            to: b1URL,
            title: "Long Preview Book 1",
            authors: ["Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: "Rowan walked down the harbor. \(filler)"),
                .init(href: "ch2.xhtml", navTitle: "Chapter 2", bodyText: "Rowan boarded the brigantine. \(filler)"),
                .init(href: "ch3.xhtml", navTitle: "Chapter 3", bodyText: "Rowan sailed into fog. \(filler)"),
                .init(href: "about.xhtml", navTitle: "About the Author", bodyText: "Elena Vance lives in Oregon and writes fantasy novels."),
                .init(href: "p1.xhtml", navTitle: "Chapter 1", bodyText: "Preview chapter one introduces Lady Morwenna. \(filler)"),
                .init(href: "p2.xhtml", navTitle: "Chapter 2", bodyText: "Preview chapter two introduces General Kaelen. \(filler)"),
                .init(href: "p3.xhtml", navTitle: "Chapter 3", bodyText: "Preview chapter three introduces Spymaster Orlov. \(filler)"),
                .init(href: "p4.xhtml", navTitle: "Chapter 4", bodyText: "Preview chapter four introduces Duchess Ysolde. \(filler)"),
                .init(href: "p5.xhtml", navTitle: "Chapter 5", bodyText: "Preview chapter five reveals Prince Zephryn. \(filler)"),
            ],
        )
        try TestEPUB.write(
            to: b2URL,
            title: "Book 2",
            authors: ["Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: "Rowan arrived in the valley. \(filler)"),
            ],
        )
        let book1 = try BookSource(bookUUID: "tail-b1", fileURL: b1URL)
        let book2 = try BookSource(bookUUID: "tail-b2", fileURL: b2URL)

        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = try await store.guardingEarlierVolumes(in: AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
        ))

        // Every preview character across all 5 trailing preview chapters MUST be hidden!
        let unmet = try await store.unmetWords(["morwenna", "kaelen", "orlov", "ysolde", "zephryn"], in: scope)
        #expect(Set(unmet) == Set(["morwenna", "kaelen", "orlov", "ysolde", "zephryn"]))
    }

    @Test("AskAnswerParser recognises '(Book 1, Section 3)' in Sources footers without leaking into prose or citing book/section numbers")
    func answerParserStripsBookSectionCitations() {
        let parsed = AskAnswerParser.parse(
            "Torin taught Kestrel to navigate the shoals and gave her his compass.\nSources: 1 (Book 1, Section 2), 2 (Book 1, Section 5)",
        )
        #expect(parsed.text == "Torin taught Kestrel to navigate the shoals and gave her his compass.")
        #expect(parsed.citations == [1, 2])

        let plural = AskAnswerParser.parse(
            "Torin sailed out at dawn.\nSources: 3 (Books 1, Section 4)",
        )
        #expect(plural.text == "Torin sailed out at dawn.")
        #expect(plural.citations == [3])
    }

    @Test("AskEngine series mode answers Book 1 character, scrubs both books' titles, labels excerpts, and vets unread Book 2 spoilers")
    func engineEndToEndAndVetting() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = Self.makeScope(book1: book1, book2: book2, book2Boundary: boundary)

        let model = ScriptedAnswerModel(
            turns: [
                .answer("Torin was Kestrel's mentor and former captain of the Iron Watch at Oakhaven.\nSources: 1 (Book 1, Section 2)"),
                .answer("Torin warned her about Varek seizing the throne.\nSources: 1"),
            ],
            contextSize: 200_000,
            runsItsOwnToolLoop: true,
        )
        let profile = AskProfile(
            name: "test-series",
            instructions: AskPromptBuilder.openAIInstructions,
            usesSearchTool: true,
            excerptLimit: 10,
            recencyPassages: 2,
            passageCeiling: 4_000,
            responseTokens: 250,
            scrubsBookIdentity: true,
            promptStyle: .sandwich,
            reminder: AskPromptBuilder.openAIReminder,
        )
        let engine = AskEngine.forQuestion(
            model: model, store: store, scope: scope, profile: profile,
        )

        var turn1Answer: AskAnswer?
        for try await event in engine.ask(question: "Who is Torin?", source: book2, boundary: boundary) {
            if case let .answered(ans) = event { turn1Answer = ans }
        }
        let ans1 = try #require(turn1Answer)
        #expect(!ans1.notYetRevealed)
        #expect(ans1.text.contains("Torin"))
        #expect(!ans1.text.contains("Book 1"))
        #expect(ans1.sources.first?.passage.bookUUID == book1.bookUUID)

        let prompt1 = await model.received.first?.prompt ?? ""
        #expect(prompt1.contains("book='1'"))
        #expect(prompt1.contains("partway through Book 2"))
        #expect(prompt1.contains(AskPromptBuilder.seriesSearchNote))
        #expect(!prompt1.contains("The Iron Crown"))
        #expect(!prompt1.contains("The Amber Throne"))

        var turn2Answer: AskAnswer?
        for try await event in engine.followUp(question: "Who did he warn her about?") {
            if case let .answered(ans) = event { turn2Answer = ans }
        }
        let ans2 = try #require(turn2Answer)
        #expect(ans2.notYetRevealed)
        #expect(ans2.origin == .withheld)
        #expect(ans2.text == AskAnswerParser.notYetSentinel)
    }

    @Test("Named recap in FTS mode searches for the named character instead of returning trailing endings")
    func namedRecapSearchesCharacterInSeriesMode() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let rawScope = Self.makeScope(book1: book1, book2: book2, book2Boundary: boundary)

        // Structural fail-closed check: before `guardingEarlierVolumes`, Book 1
        // has `extraHiddenSpines == nil` and MUST NOT leak or mark names met!
        let unguardedUnmet = try await store.unmetWords(["torin"], in: rawScope)
        #expect(unguardedUnmet == ["torin"])

        let scope = try await store.guardingEarlierVolumes(in: rawScope)

        let retriever = SeriesRetriever(store: store, scope: scope)
        let (retrieval, _) = try await retriever.retrieveWithSemantic(
            question: "What has happened to Torin so far?", limit: 10,
        )
        if case let .evidence(ranked, _) = retrieval {
            #expect(ranked.contains { $0.passage.bookUUID == book1.bookUUID && $0.passage.text.contains("Torin") })
        } else {
            Issue.record("Expected named recap to return Torin passages from Book 1")
        }
    }

    @Test("asksAboutPreviousBook matches whole tokens and ignores substrings like 'friend'")
    func asksAboutPreviousBookWholeTokensOnly() {
        #expect(SeriesRetriever.asksAboutPreviousBook("How did the previous book end?"))
        #expect(SeriesRetriever.asksAboutPreviousBook("What happened at the end of the last book?"))
        #expect(!SeriesRetriever.asksAboutPreviousBook("Who was her friend in the previous book?"))
        #expect(!SeriesRetriever.asksAboutPreviousBook("Who did they defend in the last book?"))
    }

    @Test("Passage.isCovered distinguishes identical spine/offset across different books")
    func passageCoverageDoesNotCollideAcrossBooks() {
        let b1 = Passage(spineIndex: 2, ordinal: 0, start: 0, end: 120, words: 20, text: "Book 1", bookUUID: "book-1")
        let b2 = Passage(spineIndex: 2, ordinal: 0, start: 0, end: 120, words: 20, text: "Book 2", bookUUID: "book-2")
        #expect(b1.isCovered(by: [b1]))
        #expect(!b2.isCovered(by: [b1]))
    }

    @Test("BookSearchTool searches earlier books with book labels and respects Book 2 boundary")
    func searchToolCoversSeriesSafely() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)

        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let rawScope = Self.makeScope(book1: book1, book2: book2, book2Boundary: boundary)

        // Structural fail-closed check: before `guardingEarlierVolumes`, Book 1
        // has `extraHiddenSpines == nil` and MUST NOT leak or mark names met!
        let unguardedUnmet = try await store.unmetWords(["torin"], in: rawScope)
        #expect(unguardedUnmet == ["torin"])

        let scope = try await store.guardingEarlierVolumes(in: rawScope)

        let tool = BookSearchTool(
            store: store, bookUUID: book2.bookUUID, boundary: boundary,
            callLimit: 4, passageLimit: 4, tokenCap: 1_000, scope: scope,
        )
        await tool.beginGeneration(numberingFrom: 5)

        let foundTorin = await tool.call(query: "Torin silver compass")
        #expect(foundTorin.contains("[5] (Book 1, Section"))
        #expect(foundTorin.contains("Torin"))

        let blockedVarek = await tool.call(query: "Varek Obsidian Vault")
        #expect(blockedVarek == BookSearchTool.noMatches)

        // When a character ("Kestrel") appears in BOTH Book 1 and Book 2,
        // `BookSearchTool` (with `reservesCurrentFloor: false`) MUST interleave
        // Book 2 alongside Book 1 instead of starving the current book.
        let bothBooks = await tool.call(query: "Kestrel")
        #expect(bothBooks.contains("Book 2, Section"))
        #expect(bothBooks.contains("Book 1, Section"))
    }

    @Test("Missing Book N-1 on 'Recap the previous book' returns .notYet instead of Book N's recap")
    func missingPreviousBookReturnsNotYet() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let (book1, book3) = try Self.makeSeriesBooks(in: dir)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book3)

        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = try await store.guardingEarlierVolumes(in: AskScope(
            current: .init(source: book3, boundary: boundary, bookNumber: 3),
            earlier: [.earlier(source: book1, bookNumber: 1)],
            missingNumbers: [2],
        ))
        let retriever = SeriesRetriever(store: store, scope: scope)
        let (retrieval, _) = try await retriever.retrieveWithSemantic(
            question: "Recap the previous book", limit: 10,
        )
        if case .notYet = retrieval {
            // Expected: Book 2 is missing, so never return Book 3 or Book 1 as Book 2.
        } else {
            Issue.record("Expected .notYet when Book N-1 is missing from scope")
        }
    }

    @Test("Previous-book ending route ignores stop-word prefixes promoted from names like 'The Finn'")
    func previousBookEndingRouteIgnoresStopWordNames() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let b1URL = dir.appending(path: "b1_thefinn.epub")
        let b2URL = dir.appending(path: "b2_thefinn.epub")
        let filler = String(
            repeating: "Rain fell steadily over the quiet harbor stones as lanterns flickered along the quay. ",
            count: 20,
        )
        try TestEPUB.write(
            to: b1URL,
            title: "Book One",
            authors: ["Test Author"],
            chapters: [
                .init(
                    href: "ch1.xhtml",
                    navTitle: "Chapter 1",
                    bodyText: "The Finn met Case in the alley. The Finn offered him a deal. \(filler)",
                ),
                .init(
                    href: "ch2.xhtml",
                    navTitle: "Chapter 2",
                    bodyText: "At the finale, Case and Molly parted ways at the orbital station after the heist succeeded. \(filler)",
                ),
            ],
        )
        let filler2 = String(
            repeating: "Warm afternoon sunlight slanted across the tiled courtyard where cypress shadows lengthened slowly. ",
            count: 20,
        )
        try TestEPUB.write(
            to: b2URL,
            title: "Book Two",
            authors: ["Test Author"],
            chapters: [
                .init(
                    href: "ch1.xhtml",
                    navTitle: "Chapter 1",
                    bodyText: "Years later, a new courier named Turner woke in a quiet clinic. \(filler2)",
                ),
            ],
        )
        let book1 = try BookSource(bookUUID: "stopword-b1", fileURL: b1URL)
        let book2 = try BookSource(bookUUID: "stopword-b2", fileURL: b2URL)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)

        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = try await store.guardingEarlierVolumes(in: AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
        ))
        let retriever = SeriesRetriever(store: store, scope: scope)
        let (retrieval, usedSemantic) = try await retriever.retrieveWithSemantic(
            question: "How did the previous book end?", limit: 10,
        )
        #expect(!usedSemantic)
        if case let .evidence(ranked, kind) = retrieval {
            #expect(kind == .recap)
            #expect(ranked.contains(where: { $0.passage.text.contains("orbital station") }))
        } else {
            Issue.record("Expected previous-book .recap evidence even when 'The Finn' promotes 'the' into terms.names")
        }
    }

    @Test("Named character recap pins newest bounded update (including surname-only) without crossing reading cutoff")
    func namedRecapPinsNewestBoundedUpdate() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let b1URL = dir.appending(path: "b1_recap.epub")
        let b2URL = dir.appending(path: "b2_recap.epub")
        let midBody = String(
            repeating: "Charles Friedman debated trade routes with the harbor council while Charles Friedman reviewed ledgers. ",
            count: 25,
        )
        let quietFiller = String(
            repeating: "Snow drifted silently across the mountain pass while the watchmen tended their braziers. ",
            count: 25,
        )
        try TestEPUB.write(
            to: b1URL,
            title: "Northern Ledger",
            authors: ["Test Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: midBody),
                .init(href: "ch2.xhtml", navTitle: "Chapter 2", bodyText: midBody),
                .init(href: "ch3.xhtml", navTitle: "Chapter 3", bodyText: midBody),
                .init(
                    href: "ch4.xhtml",
                    navTitle: "Chapter 4",
                    bodyText: "\(quietFiller) Word reached the port that Mr. Friedman had fled south to the islands.",
                ),
            ],
        )
        let quietFiller2 = String(
            repeating: "Copper bells chimed softly along the southern harbor while dockhands unloaded crates of spices. ",
            count: 25,
        )
        try TestEPUB.write(
            to: b2URL,
            title: "Southern Tide",
            authors: ["Test Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: "The new season opened quietly at the southern docks. \(quietFiller2)"),
                .init(
                    href: "ch2.xhtml",
                    navTitle: "Chapter 2",
                    bodyText: "SECRET UNREAD TWIST: Friedman secretly returned in disguise as the Admiral.",
                ),
            ],
        )
        let book1 = try BookSource(bookUUID: "recap-pin-b1", fileURL: b1URL)
        let book2 = try BookSource(bookUUID: "recap-pin-b2", fileURL: b2URL)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)

        // Reader has only finished Book 2 Chapter 1 (spine 0) — Chapter 2 (spine 1) is unread!
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = try await store.guardingEarlierVolumes(in: AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
        ))
        let retriever = SeriesRetriever(store: store, scope: scope)
        let (retrieval, _) = try await retriever.retrieveWithSemantic(
            question: "Remind me what happened with Charles Friedman?", limit: 4,
        )
        if case let .evidence(ranked, _) = retrieval {
            #expect(ranked.contains(where: { $0.passage.text.contains("fled south to the islands") }))
            #expect(!ranked.contains(where: { $0.passage.text.contains("SECRET UNREAD TWIST") }))
        } else {
            Issue.record("Expected named recap evidence with pinned newest mention")
        }
    }

    @Test("Identity question in series mode pins earliest introduction from Book 1")
    func identityPinsEarliestIntroduction() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let b1URL = dir.appending(path: "b1_id.epub")
        let b2URL = dir.appending(path: "b2_id.epub")
        let b1Dense = String(
            repeating: "Torin marched through the canyon with the vanguard as Torin checked the map. ",
            count: 25,
        )
        let b2Dense = String(
            repeating: "At the siege of Highwall, Torin commanded the eastern gate and Torin held the breach. ",
            count: 25,
        )
        try TestEPUB.write(
            to: b1URL,
            title: "First Watch",
            authors: ["Test Author"],
            chapters: [
                .init(
                    href: "ch1.xhtml",
                    navTitle: "Chapter 1",
                    bodyText: "Torin was introduced as a retired lighthouse keeper from Oakhaven with a silver compass.",
                ),
                .init(href: "ch2.xhtml", navTitle: "Chapter 2", bodyText: b1Dense),
                .init(href: "ch3.xhtml", navTitle: "Chapter 3", bodyText: b1Dense),
            ],
        )
        try TestEPUB.write(
            to: b2URL,
            title: "Second Watch",
            authors: ["Test Author"],
            chapters: [
                .init(href: "ch1.xhtml", navTitle: "Chapter 1", bodyText: b2Dense),
                .init(href: "ch2.xhtml", navTitle: "Chapter 2", bodyText: b2Dense),
            ],
        )
        let book1 = try BookSource(bookUUID: "id-pin-b1", fileURL: b1URL)
        let book2 = try BookSource(bookUUID: "id-pin-b2", fileURL: b2URL)
        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await store.prepare(source: book1)
        _ = try await store.prepare(source: book2)

        let boundary = ReadingBoundary(spineIndex: 1, charOffset: 100_000)
        let scope = try await store.guardingEarlierVolumes(in: AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
        ))
        let retriever = SeriesRetriever(store: store, scope: scope)
        let (retrieval, _) = try await retriever.retrieveWithSemantic(
            question: "Who is Torin?", limit: 4,
        )
        if case let .evidence(ranked, _) = retrieval {
            #expect(ranked.contains(where: { $0.passage.text.contains("retired lighthouse keeper") }))
        } else {
            Issue.record("Expected identity evidence with pinned earliest Book 1 introduction")
        }
    }

    @Test("AskScope.init structurally excludes current book, duplicates, and volumes numbered >= current")
    func scopeInitExcludesInvalidEarlierVolumes() throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }
        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 50)
        let scope = AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [
                .earlier(source: book2, bookNumber: 1), // same UUID as current → rejected
                .earlier(source: book1, bookNumber: 2), // >= currentNumber → rejected
                .earlier(source: book1, bookNumber: 1), // valid
                .earlier(source: book1, bookNumber: 1), // duplicate UUID → rejected
            ],
        )
        #expect(scope.earlier.count == 1)
        #expect(scope.earlier.first?.bookUUID == book1.bookUUID)
    }

    @Test("One broken earlier book is dropped cleanly without failing the whole question and stays honestly reported")
    func brokenEarlierVolumeDoesNotFailQuestion() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }

        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        // Prepare Book 1, strip its paratext classification row, and make its
        // index read-only so `ensureFrontMatterSpines` cannot classify it.
        let seedStore = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        _ = try await seedStore.prepare(source: book1)
        let dbURL = seedStore.indexURL(for: book1.bookUUID)
        let rawDB = try AskIndexStore.openQueue(at: dbURL)
        try await rawDB.write { db in
            try db.execute(sql: "DELETE FROM meta WHERE key = 'frontMatterSpines'")
        }
        try rawDB.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: dbURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbURL.path) }

        let store = AskIndexStore(directory: dir, paratextFilteringEnabled: false)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)
        let scope = AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 2),
            earlier: [.earlier(source: book1, bookNumber: 1)],
        )
        let model = ScriptedAnswerModel(turns: [.answer("Bramwell is the harbor master of Southport.\nSources: 1")])
        let engine = AskEngine.forQuestion(
            model: model, store: store, scope: scope, profile: .cloud,
        )

        var finalAnswer: AskAnswer?
        for try await event in engine.ask(question: "Who is Bramwell?", source: book2, boundary: boundary) {
            if case let .answered(ans) = event { finalAnswer = ans }
        }
        let answered = try #require(finalAnswer)
        #expect(!answered.notYetRevealed)
        #expect(answered.text.contains("Bramwell"))
        let effective = try #require(await engine.effectiveScope())
        #expect(!effective.isSeries)
        #expect(effective.missingNumbers == [1])
        #expect(effective.footer.contains("Book 1 wasn't searched."))
    }

    @Test("SemanticRetriever.selectPooledSpans enforces current-book floor while pooling across volumes")
    func pooledSpansEnforcesCurrentBookFloor() {
        let query: [Float] = [1, 0, 0]
        let book1Spans = (0 ..< 8).map { i in
            (
                volumeIndex: 0,
                span: EmbeddedSpan(
                    spineIndex: 0, spanOrdinal: i, startOrdinal: i, endOrdinal: i,
                    startOffset: i * 100, endOffset: (i + 1) * 100,
                    vector: [0.99 - Float(i) * 0.01, 0.1, 0],
                ),
            )
        }
        let book2Spans = (0 ..< 4).map { i in
            (
                volumeIndex: 1,
                span: EmbeddedSpan(
                    spineIndex: 0, spanOrdinal: i, startOrdinal: i, endOrdinal: i,
                    startOffset: i * 100, endOffset: (i + 1) * 100,
                    vector: [0.5 - Float(i) * 0.01, 0.8, 0],
                ),
            )
        }

        let selected = SemanticRetriever.selectPooledSpans(
            queryVector: query,
            admittedSpans: book1Spans + book2Spans,
            ftsHitsByVolume: [],
            currentVolumeIndex: 1,
            currentBoundary: ReadingBoundary(spineIndex: 1, charOffset: 0),
            limit: 10,
            currentFloor: 4,
            neighbourRadius: 0,
            recencySpans: 0,
        )
        let currentCount = selected.filter { $0.volumeIndex == 1 }.count
        let earlierCount = selected.filter { $0.volumeIndex == 0 }.count
        #expect(selected.count == 10)
        #expect(currentCount == 4)
        #expect(earlierCount == 6)
    }

    @Test("AskScope footer formats contiguous, single, and missing-book series honestly")
    func scopeFooterFormatting() throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }
        let (book1, book2) = try Self.makeSeriesBooks(in: dir)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 50)

        let single = AskScope(current: .init(source: book2, boundary: boundary))
        #expect(single.footer == boundary.footer)

        let stub1 = BookSource(bookUUID: "footer-b1", fileURL: book1.fileURL, package: book1.package)
        let stub2 = BookSource(bookUUID: "footer-b2", fileURL: book1.fileURL, package: book1.package)
        let stub3 = BookSource(bookUUID: "footer-b3", fileURL: book1.fileURL, package: book1.package)

        let contiguous = AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 4),
            earlier: [
                .earlier(source: stub1, bookNumber: 1),
                .earlier(source: stub2, bookNumber: 2),
                .earlier(source: stub3, bookNumber: 3),
            ],
        )
        #expect(contiguous.footer.contains("Searched Books 1–3 and this book up to this point."))
        #expect(!contiguous.footer.contains("wasn't searched"))

        let gapped = AskScope(
            current: .init(source: book2, boundary: boundary, bookNumber: 4),
            earlier: [
                .earlier(source: stub1, bookNumber: 1),
                .earlier(source: stub3, bookNumber: 3),
            ],
            missingNumbers: [2],
        )
        #expect(gapped.footer.contains("Searched Books 1, 3 and this book up to this point."))
        #expect(gapped.footer.contains("Book 2 wasn't searched."))
    }

    @Test("single-book AskEngine and AskPromptBuilder stay byte-for-byte identical when no series scope is active")
    func singleBookPromptStaysIdentical() async throws {
        let dir = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(dir) }
        let (_, book2) = try Self.makeSeriesBooks(in: dir)
        let store = AskIndexStore(directory: dir)
        let boundary = ReadingBoundary(spineIndex: 0, charOffset: 100_000)

        let modelSingle = ScriptedAnswerModel(turns: [.answer("Bramwell is the harbor master.\nSources: 1")])
        let modelScope = ScriptedAnswerModel(turns: [.answer("Bramwell is the harbor master.\nSources: 1")])

        let engineSingle = AskEngine.forQuestion(
            model: modelSingle, store: store, bookUUID: book2.bookUUID, boundary: boundary,
            profile: .cloud, package: book2.package,
        )
        let engineScope = AskEngine.forQuestion(
            model: modelScope, store: store,
            scope: AskScope(current: .init(source: book2, boundary: boundary)),
            profile: .cloud,
        )

        for try await _ in engineSingle.ask(question: "Who is Bramwell?", source: book2, boundary: boundary) {}
        for try await _ in engineScope.ask(question: "Who is Bramwell?", source: book2, boundary: boundary) {}

        let p1 = await modelSingle.received.first?.prompt
        let p2 = await modelScope.received.first?.prompt
        let i1 = await modelSingle.received.first?.instructions
        let i2 = await modelScope.received.first?.instructions
        #expect(p1 == p2)
        #expect(i1 == i2)
        #expect(p1?.contains("Book ") == false)

        // Verify all three prompt styles render exact single-book shape without book labels.
        let sample = Passage(spineIndex: 2, ordinal: 0, start: 0, end: 11, words: 2, text: "Hello world")
        #expect(AskPromptBuilder.excerpt(1, sample, sample.text, style: .plain) == "[1] (Section 3) Hello world")
        #expect(AskPromptBuilder.excerpt(1, sample, sample.text, style: .tagged).contains("<source>Section 3</source>"))
        #expect(AskPromptBuilder.excerpt(1, sample, sample.text, style: .sandwich) == "<doc id='1' section='3'>\nHello world\n</doc>")
    }
}
