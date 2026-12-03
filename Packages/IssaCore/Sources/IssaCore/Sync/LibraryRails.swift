import Foundation

/// A series as the library can show it: a name, and its books in reading order.
public struct SeriesGroup: Sendable, Hashable, Identifiable {
    public let name: String
    /// In `position` order, fractional positions between their neighbours and
    /// unpositioned books last — the order `LibraryDerivation.bySeries` builds.
    public let books: [Book]

    public var id: String { name }

    public init(name: String, books: [Book]) {
        self.name = name
        self.books = books
    }

    /// Where a book sits in *this* series. A book can belong to two, so the
    /// membership is looked up by name rather than taken from `series.first`.
    public func position(of book: Book) -> Double? {
        book.membership(inSeries: name)?.position
    }

    /// How long the series can be said to be: the number of books held,
    /// when their positions are exactly 1 to that number, and nil otherwise.
    ///
    /// The server numbers a book within its series but never says how many
    /// there are, so "of N" can only be what the library holds — and the book
    /// screen said it whatever the positions were: holding books 2 and 3 read
    /// "Book 2 of 2" beside a "Book 3" the same library holds. With the whole
    /// run from one, no book held contradicts it. A novella at 1.5, two books
    /// at one place, or one with no number at all, and it is not said.
    public var statedCount: Int? {
        let held = books.compactMap(position(of:)).sorted()
        guard !held.isEmpty, held.count == books.count,
              held == (1 ... held.count).map(Double.init)
        else { return nil }
        return held.count
    }

    /// Earlier whole-number books in `book`'s primary series, split into those
    /// whose text is already on this device (`usable`) and those in the library
    /// with a text edition that are not downloaded (`missing`).
    ///
    /// Whole numbers `>= 1` only: prequels (`< 1`, such as `0.1` or `0.2`) and
    /// fractional novellas (`1.5`, `2.5`) are deliberately skipped because
    /// later-published prequels and side stories frequently spoil the main
    /// numbered books. Never downloads anything (Flag 2) and treats included
    /// earlier numbered books as finished (Flag 1).
    public struct EarlierBooks: Sendable, Equatable {
        public struct Entry: Sendable, Equatable {
            public let book: Book
            public let number: Int
            public let fileURL: URL
            public init(book: Book, number: Int, fileURL: URL) {
                self.book = book
                self.number = number
                self.fileURL = fileURL
            }
        }

        public let currentNumber: Int
        public let usable: [Entry]
        public let missing: [Int]

        public static let empty = EarlierBooks(currentNumber: 0, usable: [], missing: [])
    }

    public static func earlierBooks(
        for book: Book,
        in catalogue: [Book],
        textURL: (Book) -> URL?,
    ) -> EarlierBooks {
        // Prefer a featured numbered series if present; otherwise primarySeries.
        let chosenSeries = book.series.first { $0.featured == true && $0.position != nil }
            ?? book.primarySeries
        guard let series = chosenSeries,
              let currentPos = series.position,
              currentPos.isFinite,
              currentPos >= 1,
              currentPos <= 10_000,
              currentPos == currentPos.rounded()
        else { return .empty }

        let currentNumber = Int(currentPos)
        guard currentNumber > 1 else { return .empty }

        let seriesKey = normalizedSeriesKey(series.name)
        guard !seriesKey.isEmpty else { return .empty }
        let currentLanguage = baseLanguage(book.language)
        let currentAuthors = authorKeys(of: book)

        // Collect strictly earlier whole-number siblings in the same series,
        // deduplicated by integer position (preferring a downloaded copy, then
        // the most recently positioned copy).
        var byNumber: [Int: (book: Book, url: URL?)] = [:]
        var seenUUIDs: Set<String> = [book.uuid]
        for sibling in catalogue {
            guard seenUUIDs.insert(sibling.uuid).inserted else { continue }
            guard let membership = matchingSeriesMembership(
                in: sibling, matching: series, normalizedName: seriesKey,
                currentIsLocal: book.isLocal, currentAuthors: currentAuthors,
            ),
                  let pos = membership.position,
                  pos.isFinite,
                  pos >= 1,
                  pos == pos.rounded(),
                  pos < currentPos
            else { continue }

            // Skip mismatched languages when both books declare one.
            if let currentLanguage, let siblingLanguage = baseLanguage(sibling.language),
               siblingLanguage != currentLanguage {
                continue
            }

            let number = Int(pos)
            let url = textURL(sibling)
            // Audiobook-only siblings have no text to search or download for Ask.
            guard url != nil || sibling.isLocal || sibling.isReadable else { continue }
            if let existing = byNumber[number] {
                if existing.url == nil, url != nil {
                    byNumber[number] = (sibling, url)
                } else if (existing.url != nil) == (url != nil),
                          (sibling.position?.timestamp ?? -.infinity)
                              > (existing.book.position?.timestamp ?? -.infinity) {
                    byNumber[number] = (sibling, url)
                }
            } else {
                byNumber[number] = (sibling, url)
            }
        }

        var usable: [EarlierBooks.Entry] = []
        var missing: [Int] = []
        for number in byNumber.keys.sorted() {
            guard let match = byNumber[number] else { continue }
            if let url = match.url {
                usable.append(.init(book: match.book, number: number, fileURL: url))
            } else {
                missing.append(number)
            }
        }
        return EarlierBooks(currentNumber: currentNumber, usable: usable, missing: missing)
    }

    /// Matches a positioned membership in `sibling`: by server series UUID when
    /// both books are server books, or by normalized name plus a shared author
    /// (when both books declare authors) to avoid merging unrelated series that
    /// happen to share a title.
    private static func matchingSeriesMembership(
        in sibling: Book,
        matching target: SeriesMembership,
        normalizedName: String,
        currentIsLocal: Bool,
        currentAuthors: Set<String>,
    ) -> SeriesMembership? {
        if !currentIsLocal, !sibling.isLocal, !target.uuid.isEmpty,
           let byUUID = sibling.series.first(where: { $0.uuid == target.uuid && $0.position != nil }) {
            return byUUID
        }
        guard let byName = sibling.series.first(where: {
            normalizedSeriesKey($0.name) == normalizedName && $0.position != nil
        }) else { return nil }
        let siblingAuthors = authorKeys(of: sibling)
        if !currentAuthors.isEmpty, !siblingAuthors.isEmpty,
           currentAuthors.isDisjoint(with: siblingAuthors) {
            return nil
        }
        return byName
    }

    private static func authorKeys(of book: Book) -> Set<String> {
        Set(book.authors.map {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })
    }

    private static func normalizedSeriesKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func baseLanguage(_ language: String?) -> String? {
        guard let trimmed = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty
        else { return nil }
        return trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
    }
}

/// The rails the Library's Browse screen and the Reading tab show, derived from
/// the catalogue in one pass and memoised by the app model.
///
/// Every rule that decides what is on a rail lives here rather than in a view:
/// a view body is evaluated more than once per frame, and nothing in the app
/// targets is under test. Built the way `LibraryFacets` is — one value, one
/// pass, `Equatable`, `.empty` — and rebuilt only when the catalogue changes.
public struct LibraryRails: Sendable, Equatable {
    /// How many covers a rail holds. The "See all" route shows the rest.
    public static let railLength = 12
    /// How many tag rails Browse shows; the tag menu caps itself the same way.
    public static let tagRailCount = 4

    /// Newest arrivals first, by the server's `createdAt`. Undated books are
    /// left out: they cannot be "recent" in any order.
    public let recentlyAdded: [Book]
    /// Every series with more than one book, by name. A standalone book is not
    /// a one-book series, whatever the metadata says.
    public let series: [SeriesGroup]
    /// The `.withNarration` shelf's own predicate, so the rail and the shelf
    /// its "See all" opens can never disagree about a book.
    public let withAudio: [Book]
    /// The most-used tags, each with the books that carry it. Tags on a single
    /// book are skipped — a rail of one is a label, not a place to look around
    /// (`minimumBooksPerTag`, the floor a book page's tag chip links by too).
    public let tagRails: [TagRail]
    /// Books not yet started, newest arrivals first — the Reading tab's
    /// "Up next".
    public let toRead: [Book]
    /// Books in progress by status, most recently positioned first and the
    /// ones never opened last. Uncapped: the Reading tab lists them all.
    public let reading: [Book]
    /// Every tag, with each book that carries it once, in catalogue order —
    /// `LibraryDerivation.byTag`, which the tag rails above are cut from.
    /// Kept so the app model memoises its tag index from this pass rather
    /// than grouping the whole library a second time.
    public let byTag: [String: [Book]]

    public struct TagRail: Sendable, Equatable, Identifiable {
        public let tag: String
        public let books: [Book]
        public var id: String { tag }
    }

    public static let empty = LibraryRails(books: [])

    public init(books: [Book]) {
        recentlyAdded = Array(Self.byArrival(books.filter { $0.createdAt?.value != nil })
            .prefix(Self.railLength))

        // Each book once per series and per tag, so "more than one book"
        // below counts books, not mentions. See `LibraryDerivation.grouped`.
        let derivation = LibraryDerivation(books: books)
        series = derivation.bySeries
            .filter { $0.value.count > 1 }
            .map { SeriesGroup(name: $0.key, books: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        withAudio = Array(books.filter(\.hasServableAudio).prefix(Self.railLength))

        byTag = derivation.byTag
        tagRails = byTag
            .filter { $0.value.count >= Self.minimumBooksPerTag }
            .sorted { $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count }
            .prefix(Self.tagRailCount)
            .map { TagRail(tag: $0.key, books: Array($0.value.prefix(Self.railLength))) }

        var toRead: [Book] = []
        var reading: [Book] = []
        for book in books {
            switch LibraryArrangement.stage(of: book) {
            case .toRead: toRead.append(book)
            case .reading: reading.append(book)
            case .finished: break
            }
        }
        self.toRead = Array(Self.byArrival(toRead).prefix(Self.railLength))
        self.reading = Self.byRecency(reading)
    }

    /// Newest first; undated books keep their catalogue order at the end.
    static func byArrival(_ books: [Book]) -> [Book] {
        books.sorted { left, right in
            switch (left.createdAt?.value, right.createdAt?.value) {
            case let (l?, r?): l > r
            case (nil, _?): false
            case (_?, nil): true
            case (nil, nil): false
            }
        }
    }

    /// Most recently positioned first; never-opened books at the end.
    static func byRecency(_ books: [Book]) -> [Book] {
        books.sorted { left, right in
            switch (left.position?.timestamp, right.position?.timestamp) {
            case let (l?, r?): l > r
            case (nil, _?): false
            case (_?, nil): true
            case (nil, nil): false
            }
        }
    }
}

/// What the Reading tab shows: the book to continue, the others in progress,
/// and what comes next.
public struct ReadingHome: Sendable, Equatable {
    /// The Continue card. The book with the most recent position, whatever
    /// its status — the promise is "where you left off", and it is the same
    /// book the widget shows. Only when nothing has a position does a book
    /// merely *marked* as being read lead, and then without a progress line.
    public let hero: Book?
    /// Every other book in progress by status, most recent first. Empty when
    /// the hero is the only one.
    public let alsoReading: [Book]
    /// The To-read queue, newest arrivals first.
    public let upNext: [Book]

    public static let empty = ReadingHome(books: [], rails: .empty)

    public init(books: [Book], rails: LibraryRails) {
        let hero = LibraryDerivation(books: books).continueReading.first ?? rails.reading.first
        self.hero = hero
        alsoReading = rails.reading.filter { $0.uuid != hero?.uuid }
        upNext = rails.toRead
    }

    /// Nothing to continue and nothing queued: the tab shows its prompt.
    public var isEmpty: Bool { hero == nil && upNext.isEmpty }
}
