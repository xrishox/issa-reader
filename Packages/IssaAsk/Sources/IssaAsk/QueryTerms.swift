import Foundation
import NaturalLanguage

/// What a reader's question is actually asking the index for.
///
/// Retrieval is the whole feature: a 4,096-token window cannot hold the book,
/// so the six passages this picks are the entire evidence the model gets. Three
/// things had to be handled for ordinary questions to work at all.
///
/// 1. **Names**, because "Who is the Cheshire Cat?" is a name lookup and a
///    plain token match ranks every paragraph containing "cat".
/// 2. **Kinship**, because a novel almost never repeats the word in the
///    question: a reader asks about a *cousin* and the text says *nephew*,
///    *aunt*, *family*. Expanding the group is the difference between six
///    relevant passages and none.
/// 3. **Recap**, because "what has happened so far" has no search terms in it
///    at all and must take the last passages before the boundary instead.
public struct QueryTerms: Sendable, Hashable {
    /// The question after sanitising — what the model is shown, verbatim.
    public var question: String
    /// Personal names the question mentions, either tagged by `NLTagger` or
    /// promoted because the book's own name table knows them.
    public var names: [String]
    /// Content words, stop list removed, names included.
    public var terms: [String]
    /// Terms added by kinship expansion, kept apart so the ranker can reward a
    /// passage for containing a *group*, not merely more words.
    public var kinshipGroups: [[String]]
    /// Every word in the question that looks like something the book would have
    /// had to introduce: a tagged name, a name the index recognised, a
    /// capitalised word that is not merely starting a sentence, or a
    /// lower-case word the book's name table uses in a name.
    ///
    /// This is the input to the spoiler short-circuit, and it exists because of
    /// a real answer the on-device model gave during development: asked "Who is
    /// the Cheshire Cat?" from the end of Chapter I, it was handed six excerpts
    /// containing no cat but Dinah, and answered "The Cheshire Cat is a talking
    /// cat known for his mischievous behaviour" — from memory, ten chapters
    /// ahead of the reader, in flat defiance of instructions that told it twice
    /// not to. The model cannot be relied on to refuse; the app has to.
    public var nameCandidates: [String]
    /// What shape of question this is, which decides which retrieval runs.
    public var kind: QuestionKind

    /// "What has happened so far?" and its relatives, which take the passages
    /// before the boundary rather than a search.
    ///
    /// Derived rather than stored, so there is one answer to "is this a recap"
    /// and the retriever's `switch` cannot disagree with it.
    public var isRecap: Bool { kind.isRecap }

    /// Whoever the question is about, when it is about anybody. Every retrieval
    /// path except the recap requires this of a passage before considering it.
    public var subject: Subject? { kind.subject }

    public init(
        question: String,
        names: [String],
        terms: [String],
        kinshipGroups: [[String]],
        nameCandidates: [String] = [],
        kind: QuestionKind,
    ) {
        self.question = question
        self.names = names
        self.terms = terms
        self.kinshipGroups = kinshipGroups
        self.nameCandidates = nameCandidates
        self.kind = kind
    }

    /// Longest first, so the FTS pattern leads with the most selective token.
    public var searchTokens: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for token in terms + kinshipGroups.flatMap({ $0 }) where seen.insert(token).inserted {
            ordered.append(token)
        }
        return ordered
    }

    // MARK: - Building

    /// The longest question that is worth anything. Past this it is a pasted
    /// paragraph, not a question, and every token in it dilutes the match.
    public static let maximumQuestionLength = 300

    /// - Parameter knownNames: the book's own name table, bounded by the
    ///   reading position. A token matching one is promoted to a name even when
    ///   `NLTagger` did not tag it — invented names ("Cheshire", "Bilbo") are
    ///   exactly the ones a general-purpose tagger misses, and exactly the ones
    ///   readers ask about.
    /// - Parameter bookNames: the folded words of every name in the book's
    ///   name table, *not* bounded — see `AskIndexStore.nameWords(in:)`. Read
    ///   only to decide which of the question's lower-case words the spoiler
    ///   probe checks; never a search term and never a promotion.
    public static func extract(
        from question: String, knownNames: [String] = [], bookNames: Set<String> = [],
    ) -> QueryTerms {
        let sanitised = sanitise(question)
        let known = Set(knownNames.map { $0.lowercased() })

        var names = taggedNames(in: sanitised)
        var terms: [String] = []
        for raw in tokens(in: sanitised) {
            // The possessive is stripped *here* rather than inside `tokens`,
            // which the FTS pattern tests depend on. "Ryn's" has to become the
            // name `ryn`: left alone it is neither a known name nor a term the
            // co-occurrence bonus can see, and SQLite's tokeniser reads it as
            // `ryn OR s` — which is how "What is the name of Ryn's brother?"
            // came back with a pool that never contained "Her brother, Dask".
            let token = strippingPossessive(raw)
            // Before the promotion below, not after it. Gutenberg's own header
            // page prints "**Author**: Benjamin Franklin", so `author` is in
            // the book's name table — and the promotion would make it a name
            // the FTS pattern requires. See `bookRoles`.
            guard !isBookRole(token) else { continue }
            if known.contains(token) || known.contains(where: { $0.hasPrefix(token + " ") }) {
                if !names.contains(where: { $0.lowercased() == token }) { names.append(token) }
                terms.append(token)
                continue
            }
            guard !stopWords.contains(token), token.count > 1 else { continue }
            terms.append(token)
        }
        // A tagged multi-word name contributes its parts as search tokens; FTS5
        // indexes words, not phrases.
        for name in names {
            for part in tokens(in: name).map(strippingPossessive)
                where !terms.contains(part) && part.count > 1 {
                terms.append(part)
            }
        }

        // Classified from the names already found, rather than running
        // `NLTagger` a second time: one pass over a question is a millisecond,
        // and two is two.
        let kind = QuestionReader.kind(of: sanitised, vocabulary: Vocabulary(
            known: known,
            tagged: Set(names.flatMap { tokens(in: $0).map(strippingPossessive) }),
        ))
        return QueryTerms(
            question: sanitised,
            names: names,
            terms: terms,
            kinshipGroups: Kinship.groups(matching: terms),
            // The whole question, not the clause the classifier decided on.
            // The gate read only the leading clause for a while, on the ground
            // that retrieval never looks at an aside — but the answer side
            // exempted every word of the question on the ground that this side
            // had ruled on it, so "Who is Alice? Does she ever meet the
            // Cheshire Cat?" was answered "Yes, she later meets the Cheshire
            // Cat." with neither guard having looked at the name (R-04).
            nameCandidates: nameCandidates(in: sanitised, names: names, bookNames: bookNames),
            kind: kind,
        )
    }

    /// "Ryn's" → "Ryn", "James'" → "James", everything else untouched.
    ///
    /// Applied to tokens rather than inside `tokens(in:)` on purpose: that
    /// function's output is what the FTS pattern is built from in the older
    /// call sites and in the tests, and changing it would move offsets nobody
    /// asked to move.
    public static func strippingPossessive(_ token: String) -> String {
        guard token.count > 2, token.hasSuffix("'s") else { return token }
        return String(token.dropLast(2))
    }

    /// Words the book would have had to introduce for the question to be
    /// answerable at all.
    ///
    /// Capitalisation rather than `NLTagger` alone, because the names readers
    /// ask about are the invented ones — "Cheshire", "Bilbo", "Meursault" — and
    /// a general-purpose tagger knows none of them.
    ///
    /// Every sentence's first word is skipped only when it is a word a question
    /// opens with anyway — "Who", "Did", "Tell", "Where'd", "Hey" — and checked
    /// like any other otherwise. It was skipped unconditionally, on the ground
    /// that every question starts with a capital, while the answer side
    /// exempted every word the question contained on the ground that this side
    /// had ruled on it. Together that was a hole exactly the shape of a
    /// bare-name question: "Cheshire Cat?" at the end of Chapter I probed only
    /// `cat` (met: Dinah), and an answer describing the Cat was shown because
    /// its name was in the question.
    ///
    /// **Every sentence, and lower case too** (R-04). The answer side no longer
    /// exempts anything, but this side is still the one that keeps the model
    /// from being asked at all, so it reads the whole question: a name in a
    /// second sentence is as much a name as one in the first, and "who is the
    /// cheshire cat?" names the Cat whether or not the reader reached for the
    /// shift key. A lower-case word counts when the book's own name table —
    /// the whole book's, `bookNames` — has it as part of a name: that is the
    /// signal that survives an invented name, and the probe then decides it
    /// against what has been read.
    ///
    /// Some ordinary words will be caught by this ("Is Alice British?"), and
    /// the cost of that is a "the story hasn't revealed that yet" for a question
    /// the model might have answered. That is the right way round: a wrong
    /// refusal is an annoyance the reader can rephrase past, and a wrong answer
    /// about a character forty pages ahead is the thing this feature promised
    /// not to do.
    ///
    /// - Parameter question: the whole question.
    /// - Parameter names: tagged over the whole question, filtered to the tokens
    ///   it actually contains.
    /// - Parameter bookNames: see `extract(from:knownNames:bookNames:)`.
    public static func nameCandidates(
        in question: String, names: [String], bookNames: Set<String> = [],
    ) -> [String] {
        let present = Set(tokens(in: question).map(strippingPossessive))
        // `NLTagger(.joinNames)` occasionally glues an adjacent lower-case verb
        // onto a name span ("Vera finds Macarthur"). When a span carries case,
        // keep only parts containing an uppercase letter (preserving mixed-case
        // particles like "al-Gaib" and "d'Enghien"); all-lowercase entries
        // (e.g. `knownNames` promotions) stay intact.
        var candidates = Set(names.flatMap { span -> [String] in
            if span.contains(where: \.isUppercase) {
                return span.split(whereSeparator: \.isWhitespace)
                    .filter { $0.contains(where: \.isUppercase) }
                    .flatMap { tokens(in: String($0)).map(strippingPossessive) }
            }
            return tokens(in: span).map(strippingPossessive)
        }).filter(present.contains)
        candidates.formUnion(present.filter { bookNames.contains($0) && !stopWords.contains($0) })
        let text = question as NSString
        var skippedFollowUpOpeners = Set<String>()
        var probedNonOpening = Set<String>()
        let sentences = SentenceSplitter.ranges(in: question)
        for (sentenceIndex, sentence) in sentences.enumerated() {
            var opening = true
            let questionContinues = sentenceIndex + 1 < sentences.count
            let segments = text.substring(with: sentence)
                .split(whereSeparator: \.isWhitespace)
                .flatMap(Self.splitQuestionWord)
            for (index, segment) in segments.enumerated() {
                let bare = segment.text.trimmingCharacters(in: CharacterSet.letters.inverted)
                // Punctuation-only tokens like a standalone em-dash ("—") do
                // not consume the opening position of the clause.
                guard !bare.isEmpty else {
                    if segment.opensNext { opening = true }
                    continue
                }
                // "Hey, who is…", "Okay so what…": the classifier drops these
                // from the front of the question, and so does the gate — the
                // word after them is the one the sentence had to capitalise.
                if isFiller(bare) { continue }
                // First-person contractions ("I'm", "I've", "I'd", "I'll") are
                // capitalised mid-sentence by English grammar, never as names.
                if isFirstPersonContraction(bare) {
                    opening = segment.opensNext
                    continue
                }
                // Follow-up lead-ins ("Unrelated: Describe…", "Switching
                // topics, …") are skipped only at sentence start and leave
                // `opening` true so the word that follows is still judged as a
                // sentence opener — "Unrelated: Describe…" passes while
                // "Unrelated: Dinah?" still probes `dinah`.
                if opening, isFollowUpOpener(
                    bare: bare, hasMoreWords: index + 1 < segments.count || questionContinues,
                ) {
                    if let token = tokens(in: bare).first, !bookNames.contains(token) {
                        skippedFollowUpOpeners.insert(token)
                    }
                    continue
                }
                let wasOpening = opening
                defer { opening = segment.opensNext }
                if let initial = bare.first, initial.isUppercase {
                    guard bare.count > 2 else { continue }
                    if wasOpening, opensAQuestion(bare) {
                        // `NLTagger(.joinNames)` occasionally glues a sentence-
                        // opening imperative onto the following character name
                        // ("Distinguish Ned's..." -> "Distinguish Ned"). Strip
                        // the opener from the `names` seed unless the book
                        // itself names someone that word or it is probed again
                        // mid-sentence.
                        if let token = tokens(in: bare).first, !bookNames.contains(token) {
                            skippedFollowUpOpeners.insert(token)
                        }
                        continue
                    }
                    guard !capitalisedNonNames.contains(bare.lowercased()) else { continue }
                    // Possessive-stripped, or "Ryn's" is checked against the index as
                    // `ryn's` — a word no book contains as one token, so the spoiler
                    // guard tests something that is not the name.
                    let probed = tokens(in: bare).map(strippingPossessive)
                    candidates.formUnion(probed)
                    probedNonOpening.formUnion(probed)
                } else {
                    // Lower-case prefix attached to a capitalised name
                    // ("half-Voldemort", "anti-Sauron", "al-Gaib"): probe the
                    // capitalised tail so a lowercase prefix cannot bypass the
                    // gate.
                    let tails = Self.lowerCapHyphenCandidates(in: bare)
                    if !tails.isEmpty {
                        candidates.formUnion(tails)
                        probedNonOpening.formUnion(tails)
                    }
                }
            }
        }
        let suppressedOpeners = skippedFollowUpOpeners.subtracting(probedNonOpening)
        // `bookRoles` and the fillers filtered last rather than in the loop,
        // because the seed set above comes from `NLTagger` as well as from the
        // loop: a question that capitalises "the Narrator" must not be refused
        // as naming somebody the book has not introduced, and `NLTagger` tags
        // the "Hmm" of "Hmm, who is Dinah?" as a person.
        return candidates.filter {
            $0.count > 2 && !isBookRole($0) && !isFiller($0)
                && !isFirstPersonContraction($0)
                && !suppressedOpeners.contains($0)
        }.sorted()
    }

    /// Splits a whitespace-delimited question token on unspaced word-joining
    /// punctuation (`—`, `–`, `―`, `/`, `:`, `,`, `;`) so compounds like
    /// `"Anyway—Cheshire?"`, `"Anyway,Gatsby's"`, `"Hold on,Voldemort?"`,
    /// `"friend/Cheshire?"`, or `"note:Cheshire?"` neither probe a skipped
    /// opener nor hide an unread name behind a lowercase prefix.
    static func splitQuestionWord(_ word: Substring) -> [(text: String, opensNext: Bool)] {
        var result: [(text: String, opensNext: Bool)] = []
        var current = ""
        for ch in word {
            if ch == "—" || ch == "–" || ch == "―" || ch == "/" || ch == ":" || ch == "," || ch == ";" {
                let opens = (ch == "—" || ch == ":")
                if !current.isEmpty {
                    result.append((current, opens))
                    current = ""
                } else if !result.isEmpty && opens {
                    result[result.count - 1].opensNext = true
                } else if opens {
                    result.append(("", true))
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append((current, false))
        }
        return result
    }

    /// Capitalised components following a hyphen inside a lower-case-headed
    /// word (`"half-Voldemort"` → `["voldemort"]`, `"al-Gaib"` → `["gaib"]`).
    /// Never splits `Cap-lower` (`"El-ahrairah"`, `"Kee-rash"`) or `Cap-Cap`
    /// (`"Jean-Luc"`), which must remain intact phrases.
    static func lowerCapHyphenCandidates(in bare: String) -> [String] {
        guard bare.contains("-") else { return [] }
        let parts = bare.split(separator: "-", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return [] }
        var out: [String] = []
        for part in parts.dropFirst() {
            let trimmed = String(part).trimmingCharacters(in: CharacterSet.letters.inverted)
            guard let first = trimmed.first, first.isUppercase, trimmed.count > 2,
                  !capitalisedNonNames.contains(trimmed.lowercased())
            else { continue }
            out.append(contentsOf: tokens(in: trimmed).map(strippingPossessive))
        }
        return out
    }

    /// Whether this word is the hesitation a reader types before a question —
    /// `QuestionReader.leadingFillers`, the classifier's own list. Never a
    /// name, wherever it stands: "Hmm" was probed as one, found unmet, and
    /// "Hmm, who is Dinah?" was refused without the model being asked (R-15).
    static func isFiller(_ word: String) -> Bool {
        QuestionReader.leadingFillers.contains(word.lowercased())
    }

    /// Words a sentence capitalises for grammar rather than for a person.
    ///
    /// The contrast with `capitalisedNonNames` below is the whole design. That
    /// list is exempt *everywhere* in an answer, so every word on it is a word
    /// the book can never be caught spoiling, and it stays short. This one is
    /// exempt only where a sentence had to capitalise the word anyway — the
    /// first position — so it can afford to be long: a word here is still
    /// checked in every other position it appears in.
    ///
    /// Closed-class only. Determiners, pronouns, auxiliaries, connectives and
    /// the adverbs that open sentences; nothing that names or describes. That
    /// is the test for admitting a word, and it is why these are **deliberately
    /// absent**: `will`, `may`, `mark`, `grace`, `rose`, `hope`, `faith`,
    /// `bill`, `frank`, `jack`, `art`, `dawn`, `june`, `pat`, `sue`, `victor`.
    /// Every one is a name somebody has, and membership is an exemption for
    /// ever — the cost of leaving them off is one wrong refusal that the reader
    /// can rephrase past. (`march` and `june` are exempt everywhere through
    /// `capitalisedNonNames`, which is a judgement made there, not here.)
    ///
    /// A word not on this list that opens a sentence is a candidate, and
    /// `AskIndexStore.unmetWords` then decides it per book: over-catching only
    /// costs anything when the over-caught word is absent from the part the
    /// reader has read. "Rome" is in *Alice* Chapter II — "London is the capital
    /// of Paris, and Paris is the capital of Rome" — so it is cleared from
    /// there onwards and refused before it, which is exactly right.
    static let sentenceOpeners: Set<String> = [
        // Determiners and quantifiers.
        "a", "an", "the", "this", "that", "these", "those", "each", "every",
        "some", "any", "no", "all", "both", "either", "neither", "another",
        "such", "much", "many", "few", "fewer", "several", "most", "more",
        "less", "least", "enough", "other", "half",
        // Pronouns.
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "us", "them",
        "my", "your", "his", "her", "its", "our", "their", "mine", "yours",
        "hers", "ours", "theirs", "myself", "yourself", "himself", "herself",
        "itself", "ourselves", "themselves", "who", "whom", "whose", "which",
        "what", "whatever", "whoever", "whichever", "someone", "somebody",
        "something", "anyone", "anybody", "anything", "everyone", "everybody",
        "everything", "nobody", "nothing", "none", "one", "ones",
        // Auxiliaries and copulas.
        "am", "is", "are", "was", "were", "being", "been", "be", "do", "does",
        "did", "doing", "done", "have", "has", "had", "having", "can", "could",
        "shall", "should", "would", "must", "might", "ought", "cannot",
        // Connectives.
        "and", "but", "or", "nor", "for", "yet", "so", "because", "since",
        "although", "though", "while", "whilst", "whereas", "unless", "until",
        "till", "if", "then", "than", "as", "when", "whenever", "where",
        "wherever", "after", "before", "once", "whether", "however",
        "therefore", "thus", "hence", "moreover", "furthermore",
        "nevertheless", "nonetheless", "besides", "meanwhile", "otherwise",
        "instead", "also",
        // Prepositions and particles that open a clause.
        "at", "by", "in", "on", "to", "of", "with", "without", "within",
        "from", "into", "onto", "upon", "over", "under", "above", "below",
        "through", "across", "along", "around", "behind", "beyond", "during",
        "against", "between", "among", "beside", "toward", "towards", "off",
        "out", "up", "down", "back", "away", "despite", "throughout", "beneath",
        "inside", "outside", "unlike",
        // Adverbs that open sentences.
        "not", "never", "always", "often", "sometimes", "soon", "now", "later",
        "again", "already", "almost", "nearly", "just", "only", "even",
        "quite", "rather", "very", "really", "perhaps", "maybe", "probably",
        "possibly", "certainly", "surely", "indeed", "actually", "finally",
        "eventually", "suddenly", "immediately", "still", "here", "there",
        "everywhere", "somewhere", "anywhere", "nowhere", "together", "yes",
        "well", "why", "how", "let", "there's", "it's", "that's", "here's",
        // Closed-class temporal, logical, and reference sentence openers
        // (siblings of later/meanwhile/moreover/somewhere/toward).
        "afterward", "afterwards", "earlier", "previously", "initially",
        "originally", "subsequently", "ultimately", "beforehand", "thereafter",
        "likewise", "similarly", "additionally", "consequently", "accordingly",
        "conversely", "alternatively", "overall", "elsewhere", "according",
        "regarding", "concerning",
    ]

    /// Whether a question's first word is one it would capitalise anyway.
    ///
    /// `sentenceOpeners` — the closed-class words the answer side already
    /// exempts at the start of a sentence — and the imperatives a reader opens
    /// a request with, which would otherwise be probed as names and refuse
    /// "Describe the garden." in any book that never says "describe".
    ///
    /// Contractions are read through their stem, so "Who's" is "who", "What'd"
    /// and "Where'd" are "what" and "where", "Who're" is "who" — and any
    /// negated auxiliary ("Aren't", "Didn't", "Won't") is one, because no name
    /// ends in n't. Only the possessive was stripped, so every other
    /// contraction was probed as a name, found nowhere in the book (`unicode61`
    /// reads it as "what d"), and the question refused (R-15).
    static func opensAQuestion(_ word: String) -> Bool {
        let parts = tokens(in: word)
        guard parts.count == 1 else { return false }
        let token = parts[0]
        if token.hasSuffix("n't") { return true }
        let stem = withoutContraction(token)
        return sentenceOpeners.contains(token) || sentenceOpeners.contains(stem)
            || questionImperatives.contains(stem)
    }

    /// The word a contraction was made from: "what'd" → "what", "who're" →
    /// "who", "who'd've" → "who", "ryn's" → "ryn". Anything else untouched.
    static func withoutContraction(_ token: String) -> String {
        var current = token
        for _ in 0..<2 {
            guard let suffix = contractionSuffixes.first(where: {
                current.hasSuffix($0) && current.count > $0.count
            }) else { break }
            current = String(current.dropLast(suffix.count))
        }
        return current
    }

    static let contractionSuffixes = ["'s", "'d", "'re", "'ve", "'ll", "'m"]

    /// First-person pronoun contractions capitalised mid-sentence by English
    /// grammar ("what I've read", "where I'm at"), never names. Looked up via
    /// `tokens(in:)` so both straight and curly apostrophes match identically.
    static let firstPersonContractions: Set<String> = [
        "i'm", "i've", "i'd", "i'll", "i'd've", "i'll've",
    ]

    static func isFirstPersonContraction(_ word: String) -> Bool {
        let parts = tokens(in: word)
        return parts.count == 1 && firstPersonContractions.contains(parts[0])
    }

    /// Question-only sentence-initial follow-up lead-ins. Exempted only at
    /// sentence start AND only when followed by more words ("Switching
    /// topics, …", "Unrelated: …", "Separately, …"), so a bare single-word
    /// entity query ("Switching?", "Separately?") is still probed. Never
    /// consulted on answer vetting (`AskEngine.unvettedNames`).
    static func isFollowUpOpener(bare: String, hasMoreWords: Bool) -> Bool {
        guard hasMoreWords else { return false }
        let parts = tokens(in: bare)
        return parts.count == 1 && followUpLeadIns.contains(parts[0])
    }

    /// Conversational follow-up transitions and clarifications vetted to never
    /// collide with character or place names.
    static let followUpLeadIns: Set<String> = [
        // Topic switches and discourse transitions.
        "about", "anyhow", "anyway", "anyways", "aside", "btw",
        "changing", "circling", "completely", "continuing", "different",
        "firstly", "going", "incidentally", "jumping", "lastly",
        "moving", "pivoting", "plus", "regardless", "secondly",
        "separate", "separately", "speaking", "switching",
        "tangentially", "unrelated", "unrelatedly",
        // Callbacks, clarifications, and conversational acknowledgements.
        "alright", "apparently", "basically", "briefly", "clarify",
        "confused", "elaborate", "entirely", "essentially", "expand",
        "generally", "genuinely", "gotcha", "hello", "honestly",
        "hopefully", "interesting", "meaning", "nope", "obviously",
        "oops", "personally", "presumably", "repeat", "rephrase",
        "seriously", "specifically", "technically", "thanks",
        "totally", "understood", "wondering", "yeah", "yep",
    ]

    /// The verbs a request to the book opens with. Imperatives only: nothing
    /// here could be anybody's name, which is the bar `sentenceOpeners` sets
    /// too.
    static let questionImperatives: Set<String> = [
        "tell", "describe", "explain", "summarise", "summarize", "recap",
        "remind", "give", "list", "show", "compare", "connect", "define",
        "distinguish", "identify", "outline", "reconsider", "recount", "say",
        "talk", "remember", "recall", "help", "name", "find", "please",
        "catch", "refresh",
        "whats", "whos", "wheres", "hows", "whys", "wait", "okay",
    ]

    /// Words that are capitalised in ordinary prose without naming anybody.
    /// Short on purpose: a long list here is a long list of things a book can
    /// spoil.
    static let capitalisedNonNames: Set<String> = [
        "chapter", "chapters", "section", "sections", "part", "parts",
        "book", "books", "volume", "volumes", "page", "pages",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "june", "july",
        "august", "september", "october", "november", "december",
    ]

    /// Words that name whoever *made* the book rather than anybody in it.
    ///
    /// **Its own list, and not a few more entries in either of the two above**,
    /// because those two answer different questions. `stopWords` asks "does
    /// this word carry retrieval signal?" and is deliberately short — `author`
    /// carries a great deal of signal, which is precisely the problem, and
    /// `stopWords` is consulted when building `terms` but not when building
    /// `nameCandidates`, which is the other half of the fix.
    /// `capitalisedNonNames` asks "did the sentence capitalise this for
    /// grammar?"; its members are exempt *everywhere in an answer*, so every
    /// word on it is a word the book can never be caught spoiling, and these
    /// words are lowercase in prose and would buy nothing there. This list
    /// answers a third question — "could the book have introduced this as a
    /// person?" — and the answer has to be no in three places at once: the
    /// `Subject` every retrieval path requires of every passage, the tokens the
    /// FTS pattern is built from, and the spoiler probe.
    ///
    /// **The bug**, measured on *Autobiography of Benjamin Franklin* (Gutenberg
    /// #20203). "What happened to the author's son?" made `author` the
    /// possessive owner, so `Subject.tokens` was `["author"]` and every passage
    /// had to contain the word — which in a Gutenberg non-fiction book means
    /// the boilerplate ("**Author**: Benjamin Franklin"), the editor's
    /// introduction and every "author of *X*". One excerpt came back, about Dr
    /// Mandeville and Isaac Newton, and the model answered "The author's son
    /// died." Dropping the word leaves `["happened", "son"]` and the kinship
    /// group, and the answer became "The author's son died of the small-pox." —
    /// right, and *longer*, with no prompt change at all. "Who is the author's
    /// father?" went from "Benjamin Franklin" to "Josiah Franklin" the same way.
    ///
    /// `editor` and `translator` are here for the same reason and not for a
    /// measured one: Gutenberg prints "Editor: Frank Woodworth Pine" in the
    /// header of the very book above, and a question about the editor fails
    /// identically. `narrator` is the fiction spelling of the same mistake.
    ///
    /// The cost is a book that is genuinely *about* an author: "Who is the
    /// author of *Frankenstein*?" loses one token from its query and keeps
    /// every other word. The alternative is the failure above on every memoir.
    static let bookRoles: Set<String> = [
        "author", "authors", "writer", "writers", "narrator", "narrators",
        "poet", "poets", "essayist", "essayists",
        "editor", "editors", "translator", "translators",
    ]

    /// Whether this token names the book's maker rather than a person in it.
    ///
    /// Possessive-stripped, because the reported question was "What happened to
    /// the author's son?" and the word arrives as `author's` from a reader who
    /// wrote it that way.
    static func isBookRole(_ token: String) -> Bool {
        bookRoles.contains(strippingPossessive(token.lowercased()))
    }

    /// Collapses whitespace and clamps the length. Nothing is escaped here —
    /// the FTS pattern is built by `FTS5Pattern`, which is the only thing that
    /// can be trusted to quote for SQLite's tokeniser.
    public static func sanitise(_ question: String) -> String {
        let collapsed = question
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maximumQuestionLength else { return collapsed }
        let cut = collapsed.index(collapsed.startIndex, offsetBy: maximumQuestionLength)
        let prefix = collapsed[..<cut]
        if collapsed[cut] != " ", let space = prefix.lastIndex(of: " "), space > prefix.startIndex {
            return String(prefix[..<space])
        }
        return String(prefix).trimmingCharacters(in: .whitespaces)
    }

    /// Lowercased word tokens, apostrophes and hyphens kept inside a word.
    ///
    /// A curly apostrophe is folded to a straight one, because the book's text
    /// carries whichever its typesetter used and the two must tokenise the same
    /// — this is the difference between "Alice's" matching and matching nothing.
    public static func tokens(in text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let folded = text.folding(
            options: [.diacriticInsensitive], locale: Locale(identifier: "en_US"),
        )
        for character in folded {
            if character.isLetter || character.isNumber {
                // The lowercase of one character is not always one character
                // ("İ" is two), so append the string rather than forcing it
                // back into a `Character` and trapping on a German or Turkish
                // question.
                current.append(contentsOf: character.lowercased())
            } else if character == "'" || character == "\u{2019}" || character == "-" {
                // Kept only *inside* a word, so a leading quotation mark does
                // not open a token that FTS5 then reads as a phrase.
                if !current.isEmpty { current.append("'") }
            } else if !current.isEmpty {
                out.append(current.trimmingCharacters(in: CharacterSet(charactersIn: "'")))
                current = ""
            }
        }
        if !current.isEmpty {
            out.append(current.trimmingCharacters(in: CharacterSet(charactersIn: "'")))
        }
        return out.filter { !$0.isEmpty }
    }

    static func taggedNames(in text: String) -> [String] {
        NameFinder.names(in: text, spineIndex: 0).map(\.name)
    }

    /// Questions that are asking for the story so far rather than for a fact.
    static func isRecapQuestion(_ question: String) -> Bool {
        let lowered = question.lowercased()
        return recapPatterns.contains { lowered.contains($0) }
    }

    static let recapPatterns: [String] = [
        "what has happened", "what's happened", "what happened so far",
        "recap", "summarise", "summarize", "summary",
        "catch me up", "remind me what", "where was i", "where am i",
        "what have i read", "so far in the story", "what's the story so far",
        "story so far",
    ]

    /// The interrogatives that say the answer is a person: search tokens for
    /// the ranker, but never the only thing a passage is required to contain
    /// beside its subject. See `AskRetriever.optionalTerms(_:subject:)`.
    static let personWords: Set<String> = ["who", "whom", "whose"]

    /// Words that carry no retrieval signal. Deliberately short: an aggressive
    /// stop list throws away "who", which is the one word that says the answer
    /// is a person, and the ranker wants that signal.
    static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "then", "than", "that",
        "this", "these", "those", "is", "are", "was", "were", "be", "been",
        "being", "am", "do", "does", "did", "doing", "have", "has", "had",
        "having", "of", "in", "on", "at", "to", "for", "with", "from", "by",
        "about", "into", "over", "after", "before", "up", "down", "out",
        "it", "its", "he", "she", "they", "them", "his", "her", "their",
        "i", "me", "my", "we", "us", "our", "you", "your",
        "what", "when", "where", "why", "how", "which", "there", "here",
        "so", "far", "just", "very", "can", "could", "would", "should",
        "will", "shall", "may", "might", "must", "not", "no", "yes",
        "please", "tell", "again", "any", "some", "all",
    ]
}

// MARK: -

/// Family words, grouped so a question about one reaches passages about the
/// others.
///
/// The point is recall, not synonymy: nobody claims a cousin is an aunt. A
/// novel introduces a relative once and then refers to them by name, so the
/// only paragraphs that will ever contain "cousin" are the two that introduce
/// them — and a question asked forty pages later matches neither without this.
public enum Kinship {
    /// One group per relationship a reader asks about. A term in any group
    /// pulls in the whole group.
    ///
    /// **The only place a family word is written down.** `KinRelation.all`
    /// reads its relations out of these groups rather than keeping a second
    /// list, because there were two lists and they disagreed in both
    /// directions. This one had "relative", "family", "grandparent" and
    /// "companion" and `KinRelation` had none of them, so "Who is X's
    /// relative?" never reached the kinship path at all and was answered by
    /// BM25 over the whole question; `KinRelation` had "grandmothers",
    /// "widows" and "wives" and this one had none of them, so a question using
    /// one of those expanded to nothing.
    public static let all: [[String]] = [
        ["cousin", "cousins", "relative", "relatives", "relation", "relations",
         "family", "families", "kin"],
        ["brother", "brothers", "sister", "sisters", "sibling", "siblings"],
        ["mother", "mothers", "mum", "mama", "mamma",
         "father", "fathers", "papa", "dad", "parent", "parents"],
        ["aunt", "aunts", "uncle", "uncles", "niece", "nieces", "nephew", "nephews"],
        ["husband", "husbands", "wife", "wives", "spouse", "spouses",
         "widow", "widows", "widower", "widowers", "married", "marriage"],
        ["son", "sons", "daughter", "daughters", "child", "children", "baby", "babies"],
        ["grandmother", "grandmothers", "grandma", "grandfather", "grandfathers", "grandpa",
         "grandparent", "grandparents", "grandson", "grandsons",
         "granddaughter", "granddaughters", "grandchild", "grandchildren"],
        ["friend", "friends", "friendship", "companion", "companions"],
    ]

    /// Every group at least one of these terms belongs to.
    public static func groups(matching terms: [String]) -> [[String]] {
        let lowered = Set(terms.map { $0.lowercased() })
        return all.filter { group in group.contains { lowered.contains($0) } }
    }
}
