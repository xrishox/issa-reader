import Foundation
import IssaEPUB

/// Conservative per-spine classifier for front-of-book and back-of-book
/// paratext that sits outside the story and should stay out of Ask retrieval.
///
/// The rule deliberately errs on the side of keeping ambiguous pages in the
/// index rather than ever hiding real story, a prologue, an epigraph, an
/// epilogue, a coda, an in-story appendix, a fictional foreword, or a
/// non-fiction author's own introduction or afterword:
///
/// **Front matter** (hidden once the reader has moved past the spine):
/// - Scans only leading spines strictly before the first body chapter (either
///   a numbered/labelled story heading or the first chapter-sized spine outside
///   front-matter vocabulary).
/// - A spine with no navigation title — or with *any* navigation entry outside
///   front-matter vocabulary (e.g. a combined file holding a preface and
///   Chapter 1, or a prologue/epigraph) — is never hidden.
/// - Unmistakable extras (character lists, praise, author/publisher bios,
///   also-by lists, maps, chronologies, timelines, family trees) and inherently
///   editorial notes (translator/editor/publisher notes) are hidden.
/// - `Introduction`, `Preface`, `Foreword` (`Forward`), `Author's Note`,
///   `To the Reader`, and `Note on ...` are hidden **only** when corroborated
///   by a third-party author attribution (byline or repeated third-person
///   author mentions in prose) or retrospective/edition cues.
///
/// **Back matter** (always hidden, even when the reader finishes at 100%):
/// - Only inspects spines starting strictly past 50% of the book's byte weight
///   (`EPUBPackage.spineWeights`), so small front-matter files or dozens of
///   trailing footnote files never skew the boundary.
/// - Non-preview back extras (`Glossary`, `Ars Arcanum`, `Acknowledgments`,
///   `About the Author`, `Also By`, `Copyright`, `Newsletter`, `Reading Group
///   Guide`, `Index`, `Bibliography`, corroborated `Afterword` / `Author's Note`)
///   hide **only their own spine** — never wiping out subsequent appendices or
///   later volumes in an omnibus.
/// - **Only next-book previews/excerpts** (`Preview`, `Sneak Peek`, `Teaser`,
///   `Sample Chapter`, `Read On`, `Excerpt: ...`, corroborated `Excerpt from ...`)
///   sweep up their immediately following preview chapters (`Prologue`,
///   `Chapter 1`–`3`, untitled preview files), aborting if a full volume or
///   appendix follows.
/// - Byte-weight safety caps refuse to hide more than 35% of the book's text
///   in front or 35% in back, and always leave at least two spines visible.
public enum FrontMatterClassifier: Sendable {
    /// Stored prefix in `meta['frontMatterSpines']`. Bumping this lazily
    /// recomputes the classification on next `AskIndexStore.prepare` with zero
    /// index rebuild and zero re-embedding.
    public static let version = "v4"

    /// Maximum leading spine window scanned for front matter.
    public static let maxFrontWindow = 15

    /// Maximum number of titled preview chapters swept after a next-book preview marker.
    public static let maxPreviewChapters = 4

    /// Safety cap: never hide more than 35% of the book's byte weight in front or back.
    public static let maxHiddenWeightRatio = 0.35

    /// Characters of opening text inspected per candidate spine.
    public static let openingTextLimit = 1_500

    /// Byte threshold for treating an unrecognised titled spine as a real chapter.
    private static let bodyChapterMinBytes = 6_000.0

    /// Byte threshold below which a titled spine inside a preview run counts as a title card.
    private static let previewTitleCardMaxBytes = 1_500.0

    /// Minimal navigation entry for pure classification and unit testing.
    public struct NavEntry: Sendable, Hashable {
        public var title: String
        public var href: String

        public init(title: String, href: String) {
            self.title = title
            self.href = href
        }
    }

    /// Classified paratext spine sets for one book.
    public struct Classification: Sendable, Hashable {
        public var front: Set<Int>
        public var back: Set<Int>

        public static let empty = Classification(front: [], back: [])

        public init(front: Set<Int> = [], back: Set<Int> = []) {
            self.front = front
            self.back = back
        }

        public var isEmpty: Bool { front.isEmpty && back.isEmpty }

        /// Spines hidden for queries at `spineIndex`: front-matter spines
        /// strictly behind the reader plus all back-matter spines.
        public func hidden(atSpine spineIndex: Int) -> [Int] {
            var combined = back
            for spine in front where spine < spineIndex {
                combined.insert(spine)
            }
            return combined.sorted()
        }

        /// All classified paratext spines (used for whole-book embedding progress).
        public var all: [Int] {
            front.union(back).sorted()
        }
    }

    /// Classifies front-matter and back-matter spine indices for an opened `EPUBPackage`.
    public static func classify(
        package: EPUBPackage,
        openingText: [Int: String] = [:],
    ) -> Classification {
        classify(
            title: package.metadata.title,
            authors: package.metadata.authors,
            spineHrefs: package.spine.map(\.href),
            navigation: package.navigation.map { NavEntry(title: $0.title, href: $0.href) },
            spineWeights: package.spineWeights,
            openingText: openingText,
        )
    }

    /// Returns spine indices whose classification may inspect opening text so
    /// `AskIndexStore` only reads early passages from SQLite for spines that
    /// actually need corroboration or heading checks.
    public static func candidateSpinesNeedingText(package: EPUBPackage) -> [Int] {
        candidateSpinesNeedingText(
            spineHrefs: package.spine.map(\.href),
            navigation: package.navigation.map { NavEntry(title: $0.title, href: $0.href) },
            spineWeights: package.spineWeights,
        )
    }

    static func candidateSpinesNeedingText(
        spineHrefs: [String],
        navigation: [NavEntry],
        spineWeights: [Double] = [],
    ) -> [Int] {
        let spineCount = spineHrefs.count
        guard spineCount > 2 else { return [] }
        let bySpine = groupNavigation(spineHrefs: spineHrefs, navigation: navigation)
        let weights = resolvedWeights(spineWeights, count: spineCount)
        var candidates: Set<Int> = []

        // Front corroborated candidates.
        let frontWindow = min(maxFrontWindow, spineCount)
        for spineIndex in 0 ..< frontWindow {
            guard let rawTitles = bySpine[spineIndex], !rawTitles.isEmpty else { continue }
            let norms = rawTitles.map(BookIdentityScrubber.normalised)
            if norms.contains(where: isStoryStop) { break }
            if norms.contains(where: { matchesPrefix($0, in: corroboratedIntro) }) {
                candidates.insert(spineIndex)
            }
        }

        // Back candidates strictly past 50% of book bytes: corroborated back
        // titles, excerpt titles, shifted-TOC apparatus labels, and untitled
        // spines (for standalone heading/banner/footnote checks).
        let backStart = backScanStart(weights: weights)
        for spineIndex in backStart ..< spineCount {
            if let rawTitles = bySpine[spineIndex], !rawTitles.isEmpty {
                let norms = rawTitles.map(BookIdentityScrubber.normalised)
                if norms.contains(where: {
                    matchesPrefix($0, in: corroboratedBack)
                        || matchesPrefix($0, in: ["excerpt"])
                        || matchesPrefix($0, in: shiftedTocCheckPrefixes)
                }) {
                    candidates.insert(spineIndex)
                }
            } else {
                candidates.insert(spineIndex)
            }
        }

        return candidates.sorted()
    }

    /// Pure classification over book metadata, spine hrefs, navigation entries,
    /// spine byte weights, and optional opening text per candidate spine.
    public static func classify(
        title: String?,
        authors: [String],
        spineHrefs: [String],
        navigation: [NavEntry],
        spineWeights: [Double] = [],
        openingText: [Int: String] = [:],
    ) -> Classification {
        let spineCount = spineHrefs.count
        guard spineCount > 2 else { return .empty }

        let bySpine = groupNavigation(spineHrefs: spineHrefs, navigation: navigation)
        let normalisedBookTitle = title.map(BookIdentityScrubber.normalised)
        let hasRealWeights = spineWeights.count == spineCount && spineWeights.reduce(0, +) > 0
        let weights = resolvedWeights(spineWeights, count: spineCount)

        let front = classifyFront(
            spineCount: spineCount,
            bySpine: bySpine,
            authors: authors,
            normalisedBookTitle: normalisedBookTitle,
            weights: weights,
            hasRealWeights: hasRealWeights,
            openingText: openingText,
        )
        let back = classifyBack(
            spineCount: spineCount,
            front: front,
            bySpine: bySpine,
            authors: authors,
            normalisedBookTitle: normalisedBookTitle,
            weights: weights,
            hasRealWeights: hasRealWeights,
            openingText: openingText,
        )
        return Classification(front: front, back: back)
    }

    private static func classifyFront(
        spineCount: Int,
        bySpine: [Int: [String]],
        authors: [String],
        normalisedBookTitle: String?,
        weights: [Double],
        hasRealWeights: Bool,
        openingText: [Int: String],
    ) -> Set<Int> {
        let window = min(maxFrontWindow, spineCount)
        var hidden: Set<Int> = []

        for spineIndex in 0 ..< window {
            guard let rawTitles = bySpine[spineIndex], !rawTitles.isEmpty else { continue }
            let norms = rawTitles.map(BookIdentityScrubber.normalised)
            if norms.contains(where: isStoryStop) { break }

            // Stop scanning at the first substantial unnumbered body chapter
            // (e.g. a novel whose chapters are named rather than numbered),
            // while never stopping on epigraphs or small front apparatus.
            let isFrontOrInert = norms.allSatisfy { norm in
                isEpigraph(norm)
                    || inertApparatus.contains(norm)
                    || (normalisedBookTitle != nil && norm == normalisedBookTitle)
                    || matchesPrefix(norm, in: unmistakableExtras)
                    || matchesPrefix(norm, in: inherentlyEditorial)
                    || matchesPrefix(norm, in: corroboratedIntro)
            }
            if !isFrontOrInert {
                let isSubstantial = hasRealWeights ? weights[spineIndex] >= bodyChapterMinBytes : true
                if isSubstantial { break }
                continue
            }

            var allFrontMatter = true
            var hasHideTrigger = false
            for norm in norms {
                guard !norm.isEmpty else {
                    allFrontMatter = false
                    break
                }
                if inertApparatus.contains(norm)
                    || (normalisedBookTitle != nil && norm == normalisedBookTitle) {
                    // Inert apparatus or the book's own title never hides a spine
                    // alone, only avoids vetoing a spine that also carries a trigger.
                } else if matchesPrefix(norm, in: unmistakableExtras)
                    || matchesPrefix(norm, in: inherentlyEditorial) {
                    hasHideTrigger = true
                } else if matchesPrefix(norm, in: corroboratedIntro) {
                    if hasEditorialCorroboration(
                        rawTitles: rawTitles,
                        openingText: openingText[spineIndex] ?? "",
                        authors: authors,
                        cues: editorialCues,
                    ) {
                        hasHideTrigger = true
                    } else {
                        allFrontMatter = false
                        break
                    }
                } else {
                    allFrontMatter = false
                    break
                }
            }
            if allFrontMatter, hasHideTrigger {
                hidden.insert(spineIndex)
            }
        }

        let totalWeight = weights.reduce(0, +)
        let hiddenWeight = hidden.reduce(0.0) { $0 + weights[$1] }
        if hiddenWeight > totalWeight * maxHiddenWeightRatio || (spineCount - hidden.count) < 2 {
            return []
        }
        return hidden
    }

    private static func classifyBack(
        spineCount: Int,
        front: Set<Int>,
        bySpine: [Int: [String]],
        authors: [String],
        normalisedBookTitle: String?,
        weights: [Double],
        hasRealWeights: Bool,
        openingText: [Int: String],
    ) -> Set<Int> {
        let totalWeight = weights.reduce(0, +)
        let backStart = backScanStart(weights: weights)
        var hidden: Set<Int> = []

        var spineIndex = backStart
        while spineIndex < spineCount {
            let rawTitles = bySpine[spineIndex] ?? []
            let text = openingText[spineIndex] ?? ""

            // 1) Next-book preview / excerpt trigger: sweeps up its preview
            //    chapters and trailing back-matter, aborting if a full volume
            //    or appendix follows.
            let isPreview: Bool
            if !rawTitles.isEmpty {
                isPreview = isTitledPreviewSpine(
                    rawTitles: rawTitles,
                    openingText: text,
                    authors: authors,
                    normalisedBookTitle: normalisedBookTitle,
                )
            } else {
                isPreview = isUntitledPreviewBanner(openingText: text)
            }

            if isPreview {
                let swept = sweepPreviewRun(
                    from: spineIndex,
                    spineCount: spineCount,
                    bySpine: bySpine,
                    authors: authors,
                    normalisedBookTitle: normalisedBookTitle,
                    weights: weights,
                    hasRealWeights: hasRealWeights,
                    openingText: openingText,
                    totalWeight: totalWeight,
                )
                hidden.formUnion(swept)
                spineIndex = (swept.max() ?? spineIndex) + 1
                continue
            }

            // 2) Single-spine back paratext: hides ONLY this spine so later
            //    appendices or omnibus volumes are never wiped out.
            if !rawTitles.isEmpty {
                if isTitledSingleBackSpine(
                    rawTitles: rawTitles,
                    openingText: text,
                    authors: authors,
                    normalisedBookTitle: normalisedBookTitle,
                ) {
                    hidden.insert(spineIndex)
                }
            } else if isUntitledSingleBackSpine(openingText: text) {
                hidden.insert(spineIndex)
            }

            spineIndex += 1
        }

        // Remove any overlap with front (defensive) and enforce byte-weight cap.
        hidden.subtract(front)
        let hiddenWeight = hidden.reduce(0.0) { $0 + weights[$1] }
        if hiddenWeight > totalWeight * maxHiddenWeightRatio
            || (spineCount - front.count - hidden.count) < 2 {
            return []
        }
        return hidden
    }

    /// Sweeps a next-book preview starting at `start` through its immediately
    /// following preview chapters and trailing back-matter spines. Returns
    /// `[start]` if the sweep runs into a full subsequent book (> `maxPreviewChapters`
    /// chapters, a further story heading, or > 35% of book bytes).
    private static func sweepPreviewRun(
        from start: Int,
        spineCount: Int,
        bySpine: [Int: [String]],
        authors: [String],
        normalisedBookTitle: String?,
        weights: [Double],
        hasRealWeights: Bool,
        openingText: [Int: String],
        totalWeight: Double,
    ) -> Set<Int> {
        var swept: Set<Int> = [start]
        var sweptWeight = weights[start]
        var previewChapters = 0

        for index in (start + 1) ..< spineCount {
            let rawTitles = bySpine[index] ?? []
            let text = openingText[index] ?? ""

            if rawTitles.isEmpty {
                // Never sweep small untitled footnote/endnote files placed at the end of an EPUB.
                if hasRealWeights && weights[index] < previewTitleCardMaxBytes,
                   isUntitledFootnoteOpening(openingText: text) {
                    break
                }
                // Untitled preview chapter, blank spacer, or trailing promo.
                if hasRealWeights && weights[index] >= bodyChapterMinBytes {
                    previewChapters += 1
                    if previewChapters > maxPreviewChapters {
                        return [start]
                    }
                }
                swept.insert(index)
                sweptWeight += weights[index]
            } else {
                let norms = rawTitles.map(BookIdentityScrubber.normalised)
                if norms.contains(where: isNotesHeading) || norms.contains(where: isAppendixHeading) {
                    // Never sweep across the book's own Footnotes/Notes or an Appendix.
                    break
                } else if isTitledPreviewSpine(
                    rawTitles: rawTitles,
                    openingText: text,
                    authors: authors,
                    normalisedBookTitle: normalisedBookTitle,
                ) || isTitledSingleBackSpine(
                    rawTitles: rawTitles,
                    openingText: text,
                    authors: authors,
                    normalisedBookTitle: normalisedBookTitle,
                ) || norms.allSatisfy({ inertApparatus.contains($0) }) {
                    swept.insert(index)
                    sweptWeight += weights[index]
                    // Stop after terminal legal/publisher pages so trailing
                    // footnote files placed after Copyright are never swept.
                    if norms.contains(where: { matchesPrefix($0, in: terminalBackPrefixes) }) {
                        break
                    }
                } else if norms.allSatisfy(isPreviewChapterHeading) {
                    previewChapters += 1
                    if previewChapters > maxPreviewChapters {
                        return [start]
                    }
                    swept.insert(index)
                    sweptWeight += weights[index]
                } else if norms.contains(where: isBackStoryStop) {
                    // A further story heading (e.g. Chapter 4 or Book Three in an
                    // omnibus) means a full volume follows — abort the sweep.
                    return [start]
                } else if hasRealWeights && weights[index] < previewTitleCardMaxBytes {
                    // Tiny title card for a preview chapter (e.g. Harry Potter next-book title page).
                    swept.insert(index)
                    sweptWeight += weights[index]
                } else {
                    // Real titled section of this book or another volume — stop sweeping.
                    break
                }
            }

            if sweptWeight > totalWeight * maxHiddenWeightRatio {
                return [start]
            }
        }

        return swept
    }

    // MARK: - Persistence encoding

    /// Encodes a classification for SQLite `meta['frontMatterSpines']`,
    /// e.g. `"v2:3,6|66,67,68"`.
    public static func encode(_ classification: Classification) -> String {
        let frontList = classification.front.sorted().map(String.init).joined(separator: ",")
        let backList = classification.back.sorted().map(String.init).joined(separator: ",")
        return "\(version):\(frontList)|\(backList)"
    }

    /// Decodes a `meta['frontMatterSpines']` value, returning `nil` when absent,
    /// malformed, or stamped with an older rule version.
    public static func decode(_ raw: String) -> Classification? {
        let prefix = "\(version):"
        guard raw.hasPrefix(prefix) else { return nil }
        let body = raw.dropFirst(prefix.count)
        let parts = body.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let front = decodeIndexList(parts[0]),
              let back = decodeIndexList(parts[1])
        else { return nil }
        return Classification(front: front, back: back)
    }

    private static func decodeIndexList(_ slice: Substring) -> Set<Int>? {
        if slice.isEmpty { return [] }
        var result: Set<Int> = []
        for token in slice.split(separator: ",", omittingEmptySubsequences: false) {
            guard let index = Int(token), index >= 0 else { return nil }
            result.insert(index)
        }
        return result
    }

    // MARK: - Vocabulary

    /// Inert apparatus allowed alongside a paratext trigger on the same spine,
    /// but never triggering hiding on its own.
    private static let inertApparatus: Set<String> = [
        "cover", "cover page", "front cover", "front cover image",
        "title", "title page", "titlepage", "half title", "half-title", "half title page",
        "copyright", "copyright page", "copyright notice",
        "dedication", "contents", "table of contents",
        "acknowledgments", "acknowledgements",
        "front matter", "imprint", "colophon",
    ]

    /// Unmistakable front-matter extras: always hidden once the reader moves past.
    private static let unmistakableExtras: [String] = [
        "cast of characters", "list of characters", "dramatis personae",
        "principal characters", "character list", "characters", "the characters",
        "praise", "acclaim",
        "about the author", "about the authors", "about the translator", "about the publisher",
        "also by", "books by", "other books", "other works", "other titles", "by the same author",
        "map", "maps", "chronology", "a chronology", "timeline", "family tree", "genealogy",
    ]

    /// Inherently editorial notes written by a translator, editor, or publisher.
    private static let inherentlyEditorial: [String] = [
        "translator's note", "translators' note",
        "note from the translator", "a note from the translator", "a brief note from the translator",
        "translator's postscript", "translators' postscript", "translator's afterword",
        "editor's note", "editors' note", "editors' introduction", "editor's introduction",
        "editorial note", "editor's afterword",
        "publisher's note", "note from the publisher", "a note from the publisher",
        "note on the translation", "a note on the translation", "notes on the translation",
        "note on this translation", "a note on this translation",
    ]

    /// Ambiguous front-matter headings that require editorial corroboration.
    private static let corroboratedIntro: [String] = [
        "introduction", "preface", "foreword", "forward",
        "author's note", "authors' note",
        "to the reader", "note to the reader", "a note to the reader",
        "note on", "a note on",
    ]

    /// Headings that mark the start of the story and stop the front prefix scan.
    private static let storyStopPrefixes: [String] = [
        "chapter", "prologue", "prelude", "part", "book", "act", "canto", "interlude", "overture",
    ]

    /// Story headings that must never be vetoed on a multi-entry back spine.
    private static let backStoryStopPrefixes: [String] =
        storyStopPrefixes + ["epilogue", "coda", "postlude", "appendix", "appendices"]

    /// Unmistakable next-book preview / excerpt triggers (allowed to sweep
    /// following preview chapters).
    private static let previewPrefixes: [String] = [
        "an excerpt", "read an excerpt",
        "preview", "a preview", "sneak peek", "sneak preview", "teaser",
        "sample chapter", "sample from",
        "read on", "turn the page", "keep reading", "coming soon",
    ]

    /// Terminal legal/publisher pages after which a preview sweep stops so
    /// trailing in-book footnote files are never swept.
    private static let terminalBackPrefixes: [String] = [
        "copyright", "copyright page", "copyright notice",
        "about the publisher", "colophon", "imprint",
    ]

    private static let previewSuffixes: [String] = [
        " preview", " teaser", " excerpt",
    ]

    /// Single-spine back-matter apparatus: hides ONLY its own spine.
    private static let singleBackPrefixes: [String] = [
        // Glossaries & reference apparatus
        "glossary", "pronouncing glossary", "ars arcanum",
        "pronunciation", "pronunciation guide",
        "cast of characters", "list of characters", "dramatis personae",
        "principal characters", "character list", "key to characters",
        "bibliography", "further reading", "suggestions for further reading",
        "index", "subject index", "index of", "textual variants", "references",
        // Acknowledgments, bios, promo, reading guides, legal
        "acknowledgments", "acknowledgements", "my thanks",
        "about the author", "about the authors", "about the translator",
        "about the publisher", "meet the author",
        "also by", "books by", "works by", "other books", "other works", "other titles",
        "by the same author", "more from", "more by", "also available", "also from",
        "discover more", "tor books by", "fiction by", "novels by", "have you read",
        "praise", "acclaim",
        "newsletter", "yen newsletter", "mailing list",
        "connect on social", "connect with", "buy the book",
        "reading group", "discussion questions", "book club", "study guide",
        "educator's guide", "teacher's guide", "reader's guide", "a guide for discussion",
        "p.s. insights", "about the book", "interview with",
        "credits", "permissions", "colophon",
        "copyright", "copyright page", "copyright notice",
        "backcover", "back cover",
    ]

    /// Apparatus labels checked for shifted/off-by-one TOC mismatches (e.g. *Sapiens*).
    private static let shiftedTocCheckPrefixes: [String] = [
        "acknowledgments", "acknowledgements",
        "about the author", "about the authors", "about the publisher",
        "copyright", "copyright page", "copyright notice",
        "newsletter", "credits", "permissions", "also by", "books by", "works by",
        "index", "subject index", "index of", "bibliography", "glossary", "references",
    ]

    /// Ambiguous back-matter headings that require corroboration.
    private static let corroboratedBack: [String] = [
        "afterword", "postscript", "author's postscript",
        "author's note", "authors' note",
        "a note from the author", "note from the author", "a brief note from the author",
        "from the author",
    ]

    /// Small, general, non-book-specific retrospective/edition/scholarly cues.
    private static let editorialCues: [String] = [
        "anniversary edition",
        "this edition",
        "new edition",
        "revised edition",
        "special edition",
        "centennial edition",
        "bicentennial edition",
        "american edition",
        "first published",
        "originally published",
        "when i wrote",
        "this novel",
        "the novel",
        "the novella",
        "this novella",
        "translator",
        "this translation",
        "the translation",
        "epic poem",
        "first draft",
        "in print",
    ]

    /// Unmistakable back-of-book author sign-off / next-book promo cues.
    private static let promoCues: [String] = [
        "thank you for reading",
        "thank you so much for reading",
        "thanks for reading",
        "thank you so much for taking the time to read",
        "thanks for getting this far",
        "enjoyed reading",
        "will return in",
        "next book",
        "my planning for the book",
        "never meant this book",
        "amazon author page",
        "leave a review",
        "newsletter",
        "mailing list",
        "complementary copy",
        "complimentary copy",
        "bonus content",
        "read an excerpt",
        "read on for",
        "keep reading for",
        "available from",
        "available now",
        "don't miss",
        "look out for",
        "if you enjoyed",
        "delighted to present",
        "sequel",
    ]

    /// Editorial cues plus back-of-book sign-off / next-book promo cues.
    private static let backCorroborationCues: [String] = editorialCues + promoCues

    /// Multi-word publisher preview banners on untitled trailing spines.
    private static let untitledPreviewBanners: [String] = [
        "read on for a preview", "read on for an excerpt",
        "keep reading for a preview", "keep reading for an excerpt",
        "turn the page to read", "turn the page to begin",
    ]

    /// Exact standalone first-line headings on untitled trailing spines (never
    /// matched against full prose paragraphs).
    private static let untitledStandaloneHeadings: [String] = [
        "acknowledgments", "acknowledgements",
        "about the author", "about the authors", "about the publisher",
        "also by", "books by", "works by", "other books by", "other works by",
        "more from the author",
        "copyright",
    ]

    /// Multi-word publisher promo banners on untitled trailing spines.
    private static let untitledSingleBackBanners: [String] = [
        "thank you for buying this ",
        "what's next on your reading list",
    ]

    private static let untitledCorroboratedBackHeadings: [String] = [
        "author's note", "authors' note", "a note from the author", "postscript",
    ]

    private static let romanNumerals: Set<String> = [
        "i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x",
        "xi", "xii", "xiii", "xiv", "xv", "xvi", "xvii", "xviii", "xix", "xx",
    ]

    private static let spelledNumbers: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty",
    ]

    private static let previewChapterNumbers: Set<String> = [
        "1", "2", "3", "i", "ii", "iii", "one", "two", "three",
    ]

    private static let nonNameWords: Set<String> = [
        "the", "author", "authors", "way", "far", "now", "then", "all", "no", "means",
        "itself", "himself", "herself", "themselves", "this", "that", "which", "whom",
        "their", "our", "my", "his", "her", "an", "a", "its", "one",
    ]

    private static let openingBylineHeadings: Set<String> = [
        "introduction", "preface", "foreword", "forward", "afterword", "postscript",
    ]

    private static let contradictedOpeningPrefixes: [String] = [
        "chapter", "prologue", "epilogue", "afterword", "conclusion",
        "part ", "book ", "notes", "endnotes", "footnotes", "appendix", "appendices",
    ]

    // MARK: - Helpers

    private static func resolvedWeights(_ weights: [Double], count: Int) -> [Double] {
        if weights.count == count, weights.reduce(0, +) > 0 {
            return weights
        }
        return Array(repeating: 1.0, count: count)
    }

    /// First spine whose preceding cumulative weight reaches 50% of total book weight.
    private static func backScanStart(weights: [Double]) -> Int {
        let total = weights.reduce(0, +)
        guard total > 0, weights.count > 2 else { return weights.count }
        let half = total * 0.50
        var cumulative = 0.0
        for index in weights.indices {
            if index > 0, cumulative >= half {
                return index
            }
            cumulative += weights[index]
        }
        return max(1, weights.count - 1)
    }

    private static func groupNavigation(
        spineHrefs: [String],
        navigation: [NavEntry],
    ) -> [Int: [String]] {
        var hrefToSpine: [String: Int] = [:]
        hrefToSpine.reserveCapacity(spineHrefs.count)
        for (index, href) in spineHrefs.enumerated() where hrefToSpine[href] == nil {
            hrefToSpine[href] = index
        }
        var bySpine: [Int: [String]] = [:]
        for entry in navigation {
            guard let index = hrefToSpine[entry.href] else { continue }
            bySpine[index, default: []].append(entry.title)
        }
        return bySpine
    }

    private static func matchesPrefix(_ name: String, in prefixes: [String]) -> Bool {
        for prefix in prefixes {
            if name == prefix { return true }
            guard name.hasPrefix(prefix), let next = name.dropFirst(prefix.count).first else { continue }
            if next == " " || next == ":" || next == "," || next == "-" || next == "(" {
                return true
            }
        }
        return false
    }

    private static func isEpigraph(_ norm: String) -> Bool {
        norm == "epigraph" || norm == "epigraphs"
    }

    private static func isAppendixHeading(_ norm: String) -> Bool {
        matchesPrefix(norm, in: ["appendix", "appendices"])
    }

    private static func isNotesHeading(_ norm: String) -> Bool {
        matchesPrefix(norm, in: ["footnotes", "endnotes", "notes"])
    }

    private static func isStoryStop(_ norm: String) -> Bool {
        guard !norm.isEmpty, !isEpigraph(norm) else { return false }
        if matchesPrefix(norm, in: storyStopPrefixes) { return true }
        return isNumberedHeading(norm)
    }

    private static func isBackStoryStop(_ norm: String) -> Bool {
        guard !norm.isEmpty, !isEpigraph(norm) else { return false }
        if matchesPrefix(norm, in: backStoryStopPrefixes) { return true }
        if isNumberedHeading(norm) { return true }
        let delimiter = norm.firstIndex { $0 == " " || $0 == "." || $0 == ":" || $0 == "-" }
        let lead = delimiter.map { String(norm[..<$0]) } ?? norm
        return spelledNumbers.contains(lead)
    }

    private static func isPreviewChapterHeading(_ norm: String) -> Bool {
        if matchesPrefix(norm, in: ["prologue", "prelude"]) { return true }
        if norm.hasPrefix("chapter ") {
            let rest = norm.dropFirst(8).trimmingCharacters(in: .whitespaces)
            let token = rest.split { $0 == " " || $0 == "." || $0 == ":" || $0 == "-" }.first.map(String.init) ?? ""
            return previewChapterNumbers.contains(token)
        }
        let lead = norm.split { $0 == " " || $0 == "." || $0 == ":" || $0 == "-" }.first.map(String.init) ?? ""
        return previewChapterNumbers.contains(lead)
    }

    private static func isNumberedHeading(_ norm: String) -> Bool {
        let delimiter = norm.firstIndex { $0 == " " || $0 == "." || $0 == ":" || $0 == "-" }
        let lead = delimiter.map { String(norm[..<$0]) } ?? norm
        guard !lead.isEmpty else { return false }
        if lead.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        return romanNumerals.contains(lead)
    }

    private static func isAboutBookAuthor(_ norm: String, authors: [String]) -> Bool {
        guard norm.hasPrefix("about ") else { return false }
        let restTokens = alphabeticTokens(in: String(norm.dropFirst(6))).filter { $0.count >= 2 }
        guard !restTokens.isEmpty else { return false }
        for author in authors {
            let authorTokens = Set(alphabeticTokens(in: author))
            if !authorTokens.isEmpty, restTokens.allSatisfy({ authorTokens.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func isUnmistakablePreviewEntry(_ norm: String) -> Bool {
        if norm.hasPrefix("excerpt:") || matchesPrefix(norm, in: previewPrefixes) {
            return true
        }
        let trimmed = norm.trimmingCharacters(in: CharacterSet(charactersIn: "!?.\"'"))
        return !isBackStoryStop(trimmed) && previewSuffixes.contains { trimmed.hasSuffix($0) }
    }

    private static func isSingleBackEntry(_ norm: String, authors: [String]) -> Bool {
        if matchesPrefix(norm, in: singleBackPrefixes)
            || matchesPrefix(norm, in: inherentlyEditorial) {
            return true
        }
        return isAboutBookAuthor(norm, authors: authors)
    }

    private static func isTitledPreviewSpine(
        rawTitles: [String],
        openingText: String,
        authors: [String],
        normalisedBookTitle: String?,
    ) -> Bool {
        let norms = rawTitles.map(BookIdentityScrubber.normalised)
        guard !norms.isEmpty, norms.allSatisfy({ !$0.isEmpty }) else { return false }
        if isUnmistakablePreviewEntry(norms[0]),
           !norms.dropFirst().contains(where: isBackStoryStop) {
            return true
        }
        var allOK = true
        var hasPreview = false
        for norm in norms {
            if isUnmistakablePreviewEntry(norm) {
                hasPreview = true
            } else if matchesPrefix(norm, in: ["excerpt"]) {
                if hasEditorialCorroboration(
                    rawTitles: rawTitles,
                    openingText: openingText,
                    authors: authors,
                    cues: promoCues,
                ) {
                    hasPreview = true
                } else {
                    allOK = false
                    break
                }
            } else if isSingleBackEntry(norm, authors: authors)
                || inertApparatus.contains(norm)
                || (normalisedBookTitle != nil && norm == normalisedBookTitle) {
                // Allowed alongside a preview heading.
            } else {
                allOK = false
                break
            }
        }
        return allOK && hasPreview
    }

    private static func isTitledSingleBackSpine(
        rawTitles: [String],
        openingText: String,
        authors: [String],
        normalisedBookTitle: String?,
    ) -> Bool {
        let norms = rawTitles.map(BookIdentityScrubber.normalised)
        guard !norms.isEmpty, norms.allSatisfy({ !$0.isEmpty }) else { return false }

        // Shifted/off-by-one TOC guard (e.g. *Sapiens* where "Acknowledgements"
        // points to the file opening with "Afterword: ..."): refuse to hide
        // apparatus labels whose opening line starts with a contradicting story heading.
        if norms.contains(where: { matchesPrefix($0, in: shiftedTocCheckPrefixes) }),
           openingContradictsApparatus(openingText: openingText) {
            return false
        }

        // A back-matter section with TOC subheadings on the same spine (e.g.
        // `Ars Arcanum` + `Table of Allomantic Metals`) triggers when its
        // primary heading is unmistakable back-matter and no other entry is a
        // story heading.
        if normalisedBookTitle != nil, norms.contains(normalisedBookTitle!) {
            // Do not let the book's own title (e.g. a novel titled "Index")
            // trigger back-matter hiding via the primary-heading shortcut.
        } else if isSingleBackEntry(norms[0], authors: authors),
                  !norms.dropFirst().contains(where: { isBackStoryStop($0) || isNotesHeading($0) }) {
            return true
        }

        var allBackMatter = true
        var hasTrigger = false
        for norm in norms {
            if normalisedBookTitle != nil && norm == normalisedBookTitle {
                // Book's own title never hides a spine alone.
            } else if isSingleBackEntry(norm, authors: authors) {
                hasTrigger = true
            } else if matchesPrefix(norm, in: corroboratedBack) {
                if hasEditorialCorroboration(
                    rawTitles: rawTitles,
                    openingText: openingText,
                    authors: authors,
                    cues: backCorroborationCues,
                ) {
                    hasTrigger = true
                } else {
                    allBackMatter = false
                    break
                }
            } else if inertApparatus.contains(norm) {
                // Allowed alongside a back-matter trigger on the same spine.
            } else {
                allBackMatter = false
                break
            }
        }
        return allBackMatter && hasTrigger
    }

    private static func openingContradictsApparatus(openingText: String) -> Bool {
        guard !openingText.isEmpty else { return false }
        let firstLine = firstNonEmptyLine(of: openingText)
        let folded = foldQuotes(firstLine)
        if contradictedOpeningPrefixes.contains(where: { matchesPrefix(folded, in: [$0.trimmingCharacters(in: .whitespaces)]) }) {
            return true
        }
        return isNumberedHeading(folded)
    }

    private static func isUntitledFootnoteOpening(openingText: String) -> Bool {
        let firstLine = firstNonEmptyLine(of: openingText)
        guard let first = firstLine.first else { return false }
        if first == "*" || first == "†" || first == "‡" || first == "§" { return true }
        let trimmed = first == "[" ? String(firstLine.dropFirst()) : firstLine
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return false }
        let rest = trimmed.dropFirst(digits.count)
        return rest.hasPrefix(" ") || rest.hasPrefix(". ") || rest.hasPrefix("] ")
    }

    /// Returns the first non-empty line (before any newline), trimmed.
    private static func firstNonEmptyLine(of text: String) -> String {
        for rawLine in text.prefix(400).split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return ""
    }

    private static func isUntitledPreviewBanner(openingText: String) -> Bool {
        guard !openingText.isEmpty else { return false }
        let head = foldQuotes(String(openingText.prefix(240)))
        if untitledPreviewBanners.contains(where: { head.hasPrefix($0) }) {
            return true
        }
        // Wheel of Time-style untitled preview chapters:
        // "PROLOGUE A preview of Knife of Dreams..." / "CHAPTER 1 A preview of ..."
        if (head.hasPrefix("prologue ") || head.hasPrefix("chapter 1 ") || head.hasPrefix("chapter one ")),
           head.contains("a preview of ") {
            return true
        }
        // Short standalone title card ("Excerpt from RECKLESS").
        let firstLine = foldQuotes(firstNonEmptyLine(of: openingText))
        if foldQuotes(openingText).count < 80,
           firstLine.hasPrefix("excerpt from ") || firstLine.hasPrefix("an excerpt from ") {
            return true
        }
        return false
    }

    private static func isUntitledSingleBackSpine(openingText: String) -> Bool {
        guard !openingText.isEmpty else { return false }
        let foldedHead = foldQuotes(String(openingText.prefix(openingTextLimit)))
        if untitledSingleBackBanners.contains(where: { foldedHead.hasPrefix($0) }) {
            return true
        }
        let firstLine = foldQuotes(firstNonEmptyLine(of: openingText))
        guard !firstLine.isEmpty, firstLine.count <= 80 else { return false }

        if firstLine == "about the book" {
            return true
        }
        if matchesPrefix(firstLine, in: untitledStandaloneHeadings) {
            // Avoid matching prose sentences on a single-line paragraph ("Acknowledgments were never...").
            // Standalone headings either equal the keyword or have <= 7 words and no sentence punctuation.
            let words = firstLine.split(separator: " ")
            if firstLine == "copyright" || firstLine.hasPrefix("copyright ") {
                return foldedHead.contains("all rights reserved") || foldedHead.contains("work of fiction")
            }
            if words.count <= 7, !firstLine.contains(where: { $0 == "." || $0 == "!" || $0 == "?" }) {
                return true
            }
        }

        if matchesPrefix(firstLine, in: untitledCorroboratedBackHeadings),
           firstLine.split(separator: " ").count <= 6,
           backCorroborationCues.contains(where: { containsWordPhrase($0, in: foldedHead) }) {
            return true
        }
        return false
    }

    private static let selfIntroPrefixes: [String] = [
        "i am ", "i'm ", "my name is ", "call me ", "signed ",
    ]

    private static func hasEditorialCorroboration(
        rawTitles: [String],
        openingText: String,
        authors: [String],
        cues: [String],
    ) -> Bool {
        let norms = rawTitles.map(BookIdentityScrubber.normalised)
        for norm in norms {
            if let byline = extractTitleByline(from: norm),
               isThirdPartyAuthor(byline, bookAuthors: authors) {
                return true
            }
            if cues.contains(where: { containsWordPhrase($0, in: norm) }) {
                return true
            }
        }
        guard !openingText.isEmpty else { return false }
        let head = String(openingText.prefix(openingTextLimit))
        if let byline = extractOpeningByline(from: head),
           isThirdPartyAuthor(byline, bookAuthors: authors) {
            return true
        }
        let isEssayHeading = norms.contains { norm in
            openingBylineHeadings.contains { matchesPrefix(norm, in: [$0]) }
        }
        if isEssayHeading, mentionsBookAuthorInProse(openingText: head, authors: authors) {
            return true
        }
        let folded = foldQuotes(head)
        return cues.contains { containsWordPhrase($0, in: folded) }
    }

    /// True when the opening prose of an Introduction/Foreword/Preface/Afterword
    /// on a single-author book refers to the book's own author by full name and
    /// keeps referring to them across the prose (at least 3 occurrences of a
    /// name token), excluding short signature lines and self-introductions.
    /// This distinguishes third-party essays written *about* the author from
    /// an author's own preface that mentions a podcast/brand, quote, or dateline once.
    private static func mentionsBookAuthorInProse(openingText: String, authors: [String]) -> Bool {
        guard authors.count == 1, let soleAuthor = authors.first else { return false }
        let tokens = alphabeticTokens(in: soleAuthor)
        guard tokens.count >= 2, tokens.filter({ $0.count >= 2 }).count >= 2 else { return false }
        let authorPhrase = tokens.joined(separator: " ")

        let proseLines = openingText
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.split(whereSeparator: \.isWhitespace).count > 6 }
        guard !proseLines.isEmpty else { return false }

        let prose = foldQuotes(proseLines.joined(separator: " "))
        guard containsWordPhrase(authorPhrase, in: prose) else { return false }
        if selfIntroPrefixes.contains(where: { containsWordPhrase($0 + authorPhrase, in: prose) }) {
            return false
        }
        let proseWords = prose.split { !$0.isLetter }.map(String.init)
        return tokens.filter { $0.count >= 3 }.contains { token in
            proseWords.filter { $0 == token }.count >= 3
        }
    }

    private static func foldQuotes(_ text: String) -> String {
        var folded = text.lowercased().replacingOccurrences(of: "\u{FFFC}", with: " ")
        for (curly, straight) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("—", "-"), ("–", "-")] {
            folded = folded.replacingOccurrences(of: curly, with: straight)
        }
        return folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func containsWordPhrase(_ phrase: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: phrase, range: searchStart ..< text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex
                || !text[text.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == text.endIndex
                || !text[range.upperBound].isLetter
            if beforeOK && afterOK { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    /// Extracts `<name>` from a normalised title ending in `" by <name>"`,
    /// ignoring subtitles after `:` (e.g. `"Introduction: Guided by Invisible Hands"`).
    private static func extractTitleByline(from norm: String) -> String? {
        guard let range = norm.range(of: " by ", options: .backwards) else { return nil }
        guard !norm[..<range.lowerBound].contains(":") else { return nil }
        let candidate = norm[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        let words = candidate.split(whereSeparator: \.isWhitespace)
        guard (2 ... 4).contains(words.count) else { return nil }
        let valid = words.allSatisfy { word in
            guard let first = word.first, first.isLetter else { return false }
            return word.allSatisfy { $0.isLetter || $0 == "." || $0 == "'" || $0 == "-" }
        }
        return valid ? words.joined(separator: " ") : nil
    }

    /// Extracts a capitalised third-party byline from the opening lines,
    /// e.g. `"By Bernard Knox"` or `"Afterword by Leonard Peikoff"`.
    private static func extractOpeningByline(from openingText: String) -> String? {
        // Inspect only the first two short lines so opening prose sentences
        // ("By Silicon Valley standards...") aren't mistaken for bylines.
        let lines = openingText.prefix(250)
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .split(whereSeparator: \.isNewline)
            .prefix(2)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line.count <= 80 else { continue }
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 3 else { continue }

            for index in words.indices {
                guard words[index].lowercased() == "by" else { continue }
                let validAnchor: Bool
                if index == 0 {
                    validAnchor = true
                } else {
                    let prev = words[index - 1].lowercased()
                        .trimmingCharacters(in: CharacterSet(charactersIn: ":,-"))
                    validAnchor = openingBylineHeadings.contains(prev)
                }
                guard validAnchor else { continue }

                var collected: [String] = []
                for next in words[(index + 1)...].prefix(3) {
                    let cleaned = next
                        .replacingOccurrences(of: "’", with: "'")
                        .replacingOccurrences(of: "‘", with: "'")
                        .trimmingCharacters(in: CharacterSet(charactersIn: ",;:()\"'"))
                    guard let first = cleaned.first, first.isUppercase,
                          cleaned.allSatisfy({ $0.isLetter || $0 == "." || $0 == "'" || $0 == "-" })
                    else { break }
                    collected.append(cleaned)
                }
                if collected.count >= 2 {
                    return collected.joined(separator: " ")
                }
            }
        }
        return nil
    }

    private static func isThirdPartyAuthor(_ candidate: String, bookAuthors: [String]) -> Bool {
        let knownAuthors = bookAuthors.filter { author in
            let norm = BookIdentityScrubber.normalised(author)
            return !norm.isEmpty && norm != "unknown" && norm != "anonymous"
        }
        guard !knownAuthors.isEmpty else { return false }
        let rawTokens = alphabeticTokens(in: candidate)
        guard let rawFirst = rawTokens.first, !nonNameWords.contains(rawFirst) else { return false }
        let candidateTokens = rawTokens.filter { $0.count >= 2 }
        guard let first = candidateTokens.first, !nonNameWords.contains(first) else { return false }
        for author in knownAuthors {
            let authorTokens = Set(alphabeticTokens(in: author))
            guard !authorTokens.isEmpty else { continue }
            // Match either the whole candidate or its leading two name tokens
            // (so "Stephen King When" still recognises "Stephen King").
            if candidateTokens.allSatisfy({ authorTokens.contains($0) }) {
                return false
            }
            if candidateTokens.count >= 2,
               candidateTokens.prefix(2).allSatisfy({ authorTokens.contains($0) }) {
                return false
            }
        }
        return true
    }

    private static func alphabeticTokens(in text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter }
            .map(String.init)
            .filter { !$0.isEmpty }
    }
}
