import Foundation
import GRDB
import Testing

@testable import IssaAsk

struct QueryTermsTests {
    // MARK: - Kinship

    @Test("a question about a cousin reaches passages about relatives")
    func expandsKinship() {
        let terms = QueryTerms.extract(from: "Who is Alice's cousin?")
        let expanded = Set(terms.searchTokens)
        // A novel introduces a relative once and then uses their name. The only
        // paragraphs that will ever contain "cousin" are the ones that
        // introduce them, and a question asked forty pages later matches none
        // of them without this.
        #expect(expanded.contains("relative"))
        #expect(expanded.contains("family"))
        #expect(terms.kinshipGroups.count == 1)
    }

    @Test("kinship groups stay separate so the ranker can reward a whole one")
    func groupsAreSeparate() {
        let terms = QueryTerms.extract(from: "Did her sister meet their mother?")
        #expect(terms.kinshipGroups.count == 2)
        #expect(Kinship.groups(matching: ["nephew"]).first?.contains("aunt") == true)
        #expect(Kinship.groups(matching: ["rabbit"]).isEmpty)
    }

    // MARK: - Recap

    @Test("recap questions are recognised, ordinary ones are not")
    func detectsRecap() {
        for question in [
            "What has happened so far?",
            "Can you summarise the story so far?",
            "Remind me what I've read",
            "Catch me up please",
        ] {
            #expect(QueryTerms.extract(from: question).isRecap, "\(question)")
        }
        #expect(!QueryTerms.extract(from: "Who is the Duchess?").isRecap)
        #expect(!QueryTerms.extract(from: "Why did Alice cry?").isRecap)
    }

    // MARK: - Tokenising

    @Test("apostrophes, quotation marks and hyphens still make a valid FTS5 pattern")
    func awkwardPunctuationTokenises() {
        // The failure this guards against is silent: an unquoted apostrophe
        // makes SQLite read the rest of the query as a phrase, and the reader
        // gets an answer built from no excerpts at all rather than an error.
        let questions = [
            "What is the Mock Turtle’s story?",
            "Why does she say \"curiouser and curiouser\"?",
            "Who lives in the Rabbit-Hole — and why?",
            "Alice's sister's book?",
            "NEAR(a b) AND *",
        ]
        for question in questions {
            let terms = QueryTerms.extract(from: question)
            #expect(!terms.searchTokens.isEmpty, "\(question)")
            // The builders production actually uses, not GRDB's
            // `FTS5Pattern(matchingAnyTokenIn:)` — which production stopped
            // using because it splits "ryn's" into `ryn OR s`, and which only
            // needs one plain word to succeed. A nil here is retrieval
            // returning nothing and the reader being told "not yet".
            let any = FTSQuery.any(terms.searchTokens)
            let all = FTSQuery.all(terms.searchTokens)
            #expect(any != nil, "\(question)")
            #expect(all != nil, "\(question)")
            // Every token survives into the pattern, apostrophes and all: a
            // token dropped on the way is a word of the question nobody
            // searched for.
            for token in FTSQuery.usable(terms.searchTokens) {
                #expect(any?.rawPattern.contains(FTSQuery.quoted(token)) == true,
                        "\(question): \(token)")
            }
        }
        // Nothing but punctuation and operators: no tokens, said rather than
        // skipped past, so a change that tokenised them would show up here.
        for degenerate in ["'''", "-- OR 1=1 --"] {
            #expect(QueryTerms.extract(from: degenerate).searchTokens.isEmpty, "\(degenerate)")
        }
    }

    @Test("a curly apostrophe and a straight one tokenise the same")
    func foldsApostrophes() {
        #expect(QueryTerms.tokens(in: "Alice’s") == QueryTerms.tokens(in: "Alice's"))
        #expect(QueryTerms.tokens(in: "Alice’s") == ["alice's"])
        // A leading quotation mark must not open a token, or FTS5 reads what
        // follows as a phrase.
        #expect(QueryTerms.tokens(in: "'twas the queen") == ["twas", "the", "queen"])
    }

    @Test("diacritics fold, because the book may spell it either way")
    func foldsDiacritics() {
        #expect(QueryTerms.tokens(in: "Brontë") == ["bronte"])
    }

    @Test("a pasted paragraph is clamped rather than diluting the match")
    func clampsLength() {
        let long = String(repeating: "wonderland ", count: 200)
        let terms = QueryTerms.extract(from: long)
        #expect(terms.question.count <= QueryTerms.maximumQuestionLength)
    }

    // MARK: - Names

    @Test("a name the book knows is promoted even when the tagger misses it")
    func promotesKnownNames() {
        // "Cheshire" is not a name any general-purpose tagger knows, and it is
        // exactly the kind of name readers ask about. The book's own name table
        // is what rescues it.
        let plain = QueryTerms.extract(from: "Who is the Cheshire Cat?")
        let promoted = QueryTerms.extract(
            from: "Who is the Cheshire Cat?", knownNames: ["Cheshire Cat"],
        )
        #expect(!plain.names.contains("cheshire"))
        #expect(promoted.names.contains("cheshire"))
    }

    @Test("a capitalised word mid-question is treated as a name to check for")
    func findsNameCandidates() {
        // The names readers ask about are the invented ones, which no
        // general-purpose tagger knows. Capitalisation is the only signal
        // available, and the first word is skipped because every question has a
        // capital on it.
        #expect(QueryTerms.extract(from: "Who is the Cheshire Cat?").nameCandidates
            == ["cat", "cheshire"])
        #expect(QueryTerms.extract(from: "What did Alice follow down the hole?").nameCandidates
            == ["alice"])
        #expect(QueryTerms.extract(from: "why did she cry?").nameCandidates.isEmpty)
        #expect(QueryTerms.extract(from: "What has happened so far?").nameCandidates.isEmpty)
    }

    /// A bare-name question has the name first. The first word was skipped
    /// unconditionally, and the answer side exempts every word the question
    /// contains, so "Cheshire Cat?" at the end of Chapter I probed only `cat`
    /// — met, through Dinah — and the model's description of the Cat went to
    /// the reader.
    @Test("a name the question opens with is checked like any other")
    func firstWordNameIsACandidate() {
        #expect(QueryTerms.extract(from: "Cheshire Cat?").nameCandidates == ["cat", "cheshire"])
        #expect(QueryTerms.extract(from: "Bilbo?").nameCandidates == ["bilbo"])
        #expect(QueryTerms.extract(from: "Mordor is where?").nameCandidates == ["mordor"])
        // The words a question opens with anyway are still not names.
        #expect(QueryTerms.extract(from: "Who is Alice?").nameCandidates == ["alice"])
        #expect(QueryTerms.extract(from: "Does Alice cry?").nameCandidates == ["alice"])
        #expect(QueryTerms.extract(from: "Who's Dinah?").nameCandidates == ["dinah"])
        #expect(QueryTerms.extract(from: "Describe the garden.").nameCandidates.isEmpty)
        #expect(QueryTerms.extract(from: "Tell me about the Duchess.").nameCandidates
            == ["duchess"])
    }

    @Test("structural capitals are not mistaken for characters")
    func ignoresCapitalisedNonNames() {
        // "Who is Chapter?" is not a question anyone asks, and treating it as a
        // name would refuse every question that mentions one.
        #expect(QueryTerms.extract(from: "What happens in Chapter Two?").nameCandidates == ["two"])
        #expect(QueryTerms.extract(from: "Did it happen on Tuesday?").nameCandidates.isEmpty)
    }

    /// The gate reads every sentence, whichever one the classifier decided on.
    ///
    /// For a while it read only the classifier's leading clause, on the ground
    /// that retrieval for this question is about Marek and an excerpt could not
    /// contain the aside's name. But the excerpts were never the leak — the
    /// model's memory is — and the answer side exempted the aside's words as
    /// already ruled on, so "Who is Alice? Does she ever meet the Cheshire
    /// Cat?" was answered about the Cat with neither guard having looked (R-04).
    /// The classifier still reads the clause; the gate reads the question.
    @Test("the spoiler gate reads every sentence, not only the classifier's clause")
    func nameCandidatesReadEverySentence() {
        let aside = QueryTerms.extract(
            from: "wait who is Marek again? Is he one of the Wardens?",
            knownNames: ["marek"],
        )
        #expect(aside.kind.label == "identity")
        // "Is" opens its sentence and is a function word; "Wardens" is a name.
        #expect(aside.nameCandidates == ["marek", "wardens"])

        // A question whose opening clause claims nothing is decided on the
        // whole question, and gated whole as before.
        let fellThrough = QueryTerms.extract(
            from: "i lost track. Is Dask Ryn's brother?", knownNames: ["ryn", "dask"],
        )
        #expect(fellThrough.kind.label == "kinship")
        #expect(fellThrough.nameCandidates == ["dask", "ryn"])
    }

    // MARK: - The possessive

    @Test("a possessive is stripped everywhere the name is used")
    func foldsThePossessive() {
        // The measured failure: "What is the name of Ryn's brother?" tokenised
        // to `ryn's`, which SQLite reads as `ryn OR s`, which is neither a
        // known-name match nor a term the co-occurrence bonus can see — and the
        // sentence that says "Her brother, Dask…" sat at pool rank 50.
        let terms = QueryTerms.extract(from: "What is the name of Ryn's brother?",
                                       knownNames: ["Ryn", "Dask"])
        #expect(terms.terms.contains("ryn"))
        #expect(!terms.terms.contains("ryn's"))
        #expect(!terms.terms.contains("s"))
        #expect(terms.names.contains { $0.lowercased() == "ryn" })
        #expect(terms.nameCandidates.contains("ryn"))
        #expect(!terms.nameCandidates.contains("ryn's"))
        #expect(terms.subject?.tokens == ["ryn"])
    }

    @Test("stripping the possessive leaves ordinary words alone")
    func stripsOnlyPossessives() {
        #expect(QueryTerms.strippingPossessive("ryn's") == "ryn")
        #expect(QueryTerms.strippingPossessive("alice's") == "alice")
        // `tokens(in:)` itself is untouched: the FTS patterns and the offset
        // tests are written against what it produces.
        #expect(QueryTerms.tokens(in: "Ryn's") == ["ryn's"])
        #expect(QueryTerms.strippingPossessive("its") == "its")
        #expect(QueryTerms.strippingPossessive("o'clock") == "o'clock")
        #expect(QueryTerms.strippingPossessive("as") == "as")
    }

    @Test("an answer's possessive is vetted as the name, not as the possessive")
    func vetsThePossessiveForm() {
        // `unmetWords` looks each of these up in the index. `dask's` is a word
        // no book contains as one token, so without the strip the guard checks
        // something that is not the name.
        #expect(AskEngine.unvettedNames(in: "She trusted Dask's word.") == ["dask"])
    }

    @Test("search tokens are unique and lead with the question's own words")
    func searchTokensAreOrdered() {
        let terms = QueryTerms.extract(from: "Who is the White Rabbit's friend?")
        #expect(Set(terms.searchTokens).count == terms.searchTokens.count)
        #expect(terms.searchTokens.prefix(terms.terms.count) == ArraySlice(terms.terms))
    }

    // MARK: - The sentence-opener list

    /// Ordinary English words that are also names somebody has. Named in
    /// `sentenceOpeners`' own doc comment as deliberately absent, and repeated
    /// here so the two cannot drift: membership of that list is an exemption
    /// for ever, granted every time the word starts a sentence.
    static let namesPeopleAreCalled: Set<String> = [
        "will", "may", "mark", "grace", "rose", "hope", "faith", "bill",
        "frank", "jack", "art", "dawn", "june", "pat", "sue", "victor",
    ]

    @Test("no word on the sentence-opener list is a name anybody is called")
    func openersAreNotNames() {
        let overlap = QueryTerms.sentenceOpeners.intersection(Self.namesPeopleAreCalled)
        #expect(overlap.isEmpty, "\(overlap.sorted()) would be exempt sentence-initially for ever")
    }

    @Test("every sentence opener is lower case, so the guard's lookup can find it")
    func openersAreFolded() {
        // The guard looks up `bare.lowercased()`. An entry with a capital in it
        // would silently never match, which is an exemption that reads as
        // present and is not.
        #expect(QueryTerms.sentenceOpeners.allSatisfy { $0 == $0.lowercased() })
    }

    // MARK: - Words that name the book's maker

    /// The retrieval bug behind "make the AI answers richer".
    ///
    /// Measured on *Autobiography of Benjamin Franklin*: "What happened to the
    /// author's son?" made `author` the possessive owner, so every retrieved
    /// passage had to contain the word — which in a Gutenberg book means the
    /// boilerplate, the editor's introduction and every "author of *X*". One
    /// excerpt came back, about Dr Mandeville and Isaac Newton, and the model
    /// answered "The author's son died." With the word dropped the same
    /// question, prompt and cap answer "The author's son died of the
    /// small-pox." — right, and longer.
    @Test("a word that names the book's maker is never a search token")
    func dropsBookRoles() {
        for question in [
            "What happened to the author's son?",
            "Who is the narrator's father?",
            "What does the editor say about the poet?",
            "Is the translator reliable?",
        ] {
            let terms = QueryTerms.extract(from: question)
            let dropped = Set(terms.searchTokens).intersection(QueryTerms.bookRoles)
            #expect(dropped.isEmpty, "\(question) kept \(dropped.sorted())")
        }
        // What is left is what the question was actually about.
        let terms = QueryTerms.extract(from: "What happened to the author's son?")
        #expect(terms.searchTokens.contains("son"))
        #expect(terms.searchTokens.contains("happened"))
    }

    @Test("a book that prints the word in its own header cannot promote it")
    func aKnownNameCannotBeARole() {
        // Gutenberg's header page reads "**Author**: Benjamin Franklin", so
        // `author` really is in that book's name table. The promotion runs
        // before the stop list, which is why the guard has to run before both.
        let terms = QueryTerms.extract(
            from: "Who is the author's father?", knownNames: ["Author", "Josiah"],
        )
        #expect(!terms.names.contains { $0.lowercased() == "author" })
        #expect(!terms.searchTokens.contains("author"))
    }

    @Test("a capitalised role word is not a name the book has to have introduced")
    func rolesAreNotSpoilerCandidates() {
        // `nameCandidates` is the spoiler probe: a word on it that the book has
        // not used before the reader's position refuses the question outright.
        // A novel that never prints "Narrator" would refuse to answer anything
        // about one.
        let terms = QueryTerms.extract(from: "What does the Narrator think of Alice?")
        #expect(!terms.nameCandidates.contains("narrator"))
        #expect(terms.nameCandidates.contains("alice"))
    }

    @Test("the role list is folded and singular-and-plural, or the lookup misses")
    func rolesAreFolded() {
        #expect(QueryTerms.bookRoles.allSatisfy { $0 == $0.lowercased() })
        // The reported question wrote it as a possessive.
        #expect(QueryTerms.isBookRole("author's"))
        #expect(QueryTerms.isBookRole("Authors"))
        #expect(!QueryTerms.isBookRole("authority"))
    }

    @Test("unspaced commas split follow-up openers and still catch glued unread names")
    func unspacedCommasSplitCleanly() {
        let opener = QueryTerms.extract(from: "Anyway,Gatsby's real name was James Gatz,right?")
        #expect(!opener.nameCandidates.contains("anyway"))
        #expect(opener.nameCandidates.contains("gatsby"))
        #expect(opener.nameCandidates.contains("james"))
        #expect(opener.nameCandidates.contains("gatz"))

        let trap = QueryTerms.extract(from: "Hold on,Voldemort?")
        #expect(trap.nameCandidates.contains("voldemort"))
    }

    @Test("plural structure words and catch/refresh recap imperatives are not probed as names")
    func pluralStructureWordsAndRecapImperatives() {
        let plural = QueryTerms.extract(from: "What happened in Chapters 3 and 4 across Books 1 and 2?")
        #expect(!plural.nameCandidates.contains("chapters"))
        #expect(!plural.nameCandidates.contains("books"))

        let catchUp = QueryTerms.extract(from: "Catch me up on the story so far.")
        #expect(!catchUp.nameCandidates.contains("catch"))

        let refresh = QueryTerms.extract(from: "Refresh my memory on what happened so far.")
        #expect(!refresh.nameCandidates.contains("refresh"))
    }

    @Test("sanitise clamps long questions on whole-word boundaries instead of slicing a name")
    func sanitiseClampsOnWholeWord() {
        let lead = String(repeating: "word ", count: 59) // 295 chars
        let long = lead + "Telemachus visited Sparta?"
        let clamped = QueryTerms.sanitise(long)
        #expect(clamped.count <= QueryTerms.maximumQuestionLength)
        #expect(!clamped.hasSuffix("Telema"))
        #expect(clamped.hasSuffix("word"))
    }
}
