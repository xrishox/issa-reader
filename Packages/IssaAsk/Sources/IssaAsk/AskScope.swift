import Foundation

/// What a question may read: the book currently open up to the reader's place,
/// plus any earlier downloaded whole-number books of its series (oldest first).
///
/// Captured by value on the main actor when a question is asked, so neither
/// turning pages nor a catalogue sync can widen what a running question or its
/// follow-ups are allowed to see.
///
/// Earlier volumes structurally derive `.endOfBook`, forced paratext/preview
/// filtering, and value-captured per-scope extra hidden spines (populated by
/// `AskIndexStore.guardingEarlierVolumes(in:)` — nil fails closed).
public struct AskScope: Sendable {
    public struct Volume: Sendable {
        public let source: BookSource
        public let boundary: ReadingBoundary
        /// Whole-number position in the series (e.g. `4`), nil outside a series.
        public let bookNumber: Int?
        /// True only for finished earlier volumes, derived by `AskScope`.
        public let isEarlier: Bool
        /// Per-scope defense-in-depth hidden spines (inert front pages, back-matter
        /// tail cut, and Book-N overlap guard). Nil on an earlier volume until
        /// `AskIndexStore.guardingEarlierVolumes(in:)` validates it, causing
        /// `AskIndexStore` to fail closed if unguarded.
        let extraHiddenSpines: Set<Int>?

        public init(
            source: BookSource,
            boundary: ReadingBoundary,
            bookNumber: Int? = nil,
        ) {
            self.source = source
            self.boundary = boundary
            self.bookNumber = bookNumber
            self.isEarlier = false
            self.extraHiddenSpines = nil
        }

        /// Earlier volume constructor: always bounded at `.endOfBook` with
        /// paratext & next-book preview filtering structurally enforced.
        public static func earlier(source: BookSource, bookNumber: Int) -> Volume {
            Volume(earlierSource: source, bookNumber: bookNumber, extraHiddenSpines: nil)
        }

        private init(earlierSource: BookSource, bookNumber: Int, extraHiddenSpines: Set<Int>?) {
            self.source = earlierSource
            self.boundary = .endOfBook
            self.bookNumber = bookNumber
            self.isEarlier = true
            self.extraHiddenSpines = extraHiddenSpines
        }

        func withExtraHiddenSpines(_ hidden: Set<Int>) -> Volume {
            guard isEarlier, let num = bookNumber else { return self }
            return Volume(earlierSource: source, bookNumber: num, extraHiddenSpines: hidden)
        }

        public var bookUUID: String { source.bookUUID }

        /// Numeric label sent in prompts ("2"), never a book title.
        public var numberLabel: String? { bookNumber.map(String.init) }

        /// Per-call override for `AskIndexStore`: `true` forces filtering on
        /// for earlier volumes; `nil` respects the reader's current-book switch.
        var skipsParatextOverride: Bool? { isEarlier ? true : nil }

        /// First story spine (skipping inert cover/title/copyright pages on
        /// finished earlier volumes so title pages do not leak into prompts).
        var earlierStoryStart: Int {
            isEarlier ? BookIdentityScrubber.storyStart(package: source.package) : 0
        }
    }

    public let current: Volume
    /// Earlier volumes in ascending series order (oldest first).
    public let earlier: [Volume]
    /// Earlier whole-number books in the library that were not searched
    /// (not on device, or failed to open/classify — named honestly in the footer).
    public let missingNumbers: [Int]

    public init(
        current: Volume,
        earlier: [Volume] = [],
        missingNumbers: [Int] = [],
    ) {
        self.current = Volume(
            source: current.source,
            boundary: current.boundary,
            bookNumber: current.bookNumber,
        )
        // Normalise every earlier entry through `.earlier`, structurally rejecting
        // the current book itself, duplicates, or any volume numbered >= current.
        var seenUUIDs: Set<String> = [current.bookUUID]
        var normalized: [Volume] = []
        for vol in earlier {
            guard let num = vol.bookNumber, num >= 1 else { continue }
            if let currentNum = current.bookNumber, num >= currentNum { continue }
            guard seenUUIDs.insert(vol.bookUUID).inserted else { continue }
            var clean = Volume.earlier(source: vol.source, bookNumber: num)
            if let extra = vol.extraHiddenSpines {
                clean = clean.withExtraHiddenSpines(extra)
            }
            normalized.append(clean)
        }
        normalized.sort { ($0.bookNumber ?? 0) < ($1.bookNumber ?? 0) }
        self.earlier = normalized
        self.missingNumbers = Array(Set(missingNumbers)).sorted()
    }

    /// Re-locks `current` to the `(source, boundary)` actually passed to `ask`.
    func locked(source: BookSource, boundary: ReadingBoundary) -> AskScope {
        AskScope(
            current: Volume(source: source, boundary: boundary, bookNumber: current.bookNumber),
            earlier: earlier,
            missingNumbers: missingNumbers,
        )
    }

    /// Returns a narrower scope with `failedUUIDs` dropped and their book
    /// numbers recorded in `missingNumbers` (fail-closed honest footer).
    func dropping(failedUUIDs: Set<String>) -> AskScope {
        guard !failedUUIDs.isEmpty else { return self }
        var kept: [Volume] = []
        var missing = missingNumbers
        for vol in earlier {
            if failedUUIDs.contains(vol.bookUUID) {
                if let n = vol.bookNumber { missing.append(n) }
            } else {
                kept.append(vol)
            }
        }
        return AskScope(current: current, earlier: kept, missingNumbers: missing)
    }

    /// Every volume in chronological series order (earlier books, then current).
    public var volumes: [Volume] { earlier + [current] }

    public var isSeries: Bool { !earlier.isEmpty }

    public func volume(for bookUUID: String) -> Volume? {
        guard !bookUUID.isEmpty else { return nil }
        if current.bookUUID == bookUUID { return current }
        return earlier.first { $0.bookUUID == bookUUID }
    }

    /// Chronological sort index (`0 ..< earlier.count` for earlier volumes,
    /// `earlier.count` for the current book).
    public func volumeOrder(for bookUUID: String) -> Int {
        if current.bookUUID == bookUUID || bookUUID.isEmpty { return earlier.count }
        return earlier.firstIndex { $0.bookUUID == bookUUID } ?? earlier.count
    }

    /// Numeric book label for an excerpt (`"2"`), or `nil` outside a series.
    public func bookLabel(for passage: Passage) -> String? {
        guard isSeries else { return nil }
        return volume(for: passage.bookUUID)?.numberLabel
    }

    /// Whether `passage` comes from an earlier book rather than the open book.
    public func isEarlierBook(_ passage: Passage) -> Bool {
        !passage.bookUUID.isEmpty && passage.bookUUID != current.bookUUID
    }

    /// Honest footer naming which earlier books were searched and any that
    /// were not searched. Matches `ReadingBoundary.footer` verbatim when no
    /// earlier volumes or missing books are present.
    public var footer: String {
        if !isSeries {
            guard !missingNumbers.isEmpty else { return current.boundary.footer }
            let missing = Self.formatBookList(missingNumbers)
            let verb = missingNumbers.count == 1 ? "wasn't" : "weren't"
            return "Searched this book up to this point. \(missing) \(verb) searched. The AI model can hallucinate or generate incorrect answers."
        }
        let searched = Self.formatBookList(earlier.compactMap(\.bookNumber))
        var sentence = "Searched \(searched) and this book up to this point."
        if !missingNumbers.isEmpty {
            let missing = Self.formatBookList(missingNumbers)
            let verb = missingNumbers.count == 1 ? "wasn't" : "weren't"
            sentence += " \(missing) \(verb) searched."
        }
        return sentence + " The AI model can hallucinate or generate incorrect answers."
    }

    /// Concise list of book numbers: `"Book 1"`, `"Books 1–3"`, `"Books 1, 3"`.
    public static func formatBookList(_ numbers: [Int]) -> String {
        let sorted = Array(Set(numbers)).sorted()
        guard let first = sorted.first, let last = sorted.last else { return "earlier books" }
        if sorted.count == 1 { return "Book \(first)" }
        if sorted.count == last - first + 1 { return "Books \(first)–\(last)" }
        return "Books " + sorted.map(String.init).joined(separator: ", ")
    }
}
