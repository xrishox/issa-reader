#if !os(tvOS)
import Foundation
import IssaAsk
import IssaCore
import IssaEPUB

/// Earlier whole-number books resolved from the reader's library for Series Ask.
///
/// Pure data resolved on the main actor from Storyteller's `Book.series` (and
/// local EPUB series metadata): whole numbers `1 ..< N` only (`< 1` prequels
/// and fractional novellas skipped), and already-downloaded text editions only
/// (never downloads anything).
struct AskSeriesResolution: Equatable, Sendable {
    let currentNumber: Int
    let usable: [SeriesGroup.EarlierBooks.Entry]
    let missingNumbers: [Int]
    let failedNumbers: [Int]

    init(
        currentNumber: Int,
        usable: [SeriesGroup.EarlierBooks.Entry],
        missingNumbers: [Int],
        failedNumbers: [Int] = [],
    ) {
        self.currentNumber = currentNumber
        self.usable = usable
        self.missingNumbers = missingNumbers
        self.failedNumbers = failedNumbers
    }

    static let empty = AskSeriesResolution(currentNumber: 0, usable: [], missingNumbers: [])

    var isEmpty: Bool { usable.isEmpty }

    /// All earlier whole-number books that will not be searched (both not
    /// downloaded and unreadable), passed into `AskScope.missingNumbers`.
    var allMissingNumbers: [Int] {
        Array(Set(missingNumbers + failedNumbers)).sorted()
    }

    /// Label for the side-by-side series send button.
    ///
    /// Uses `"Ask Books 1–N"` only when every earlier whole-number book `1..<N`
    /// is ready on the device; falls back to `"Ask series"` whenever there is
    /// a gap so the button never implies a missing book is searched.
    var buttonTitle: String {
        let numbers = usable.map(\.number)
        let isContiguousFromOne = allMissingNumbers.isEmpty
            && numbers.count == currentNumber - 1
            && numbers == Array(1 ..< currentNumber)
        return isContiguousFromOne ? "Ask Books 1–\(currentNumber)" : "Ask series"
    }

    /// One-line caption under the send buttons naming which earlier books will
    /// be searched and sent, plus any earlier library books not on the device.
    var scopeCaption: String {
        let searched = AskScope.formatBookList(usable.map(\.number))
        let pronoun = usable.count == 1 ? "it" : "them"
        var line = "Series searches \(searched) and sends excerpts from \(pronoun) alongside this book up to here."
        if !missingNumbers.isEmpty {
            let missing = AskScope.formatBookList(missingNumbers)
            let verb = missingNumbers.count == 1 ? "isn't downloaded." : "aren't downloaded."
            line += " \(missing) \(verb)"
        }
        if !failedNumbers.isEmpty {
            let failed = AskScope.formatBookList(failedNumbers)
            line += " \(failed) couldn't be opened."
        }
        return line
    }

    /// Opens each earlier EPUB's central directory (call off the main actor)
    /// and returns `AskScope.Volume`s with forced paratext/preview filtering,
    /// plus the book numbers of any volumes that failed to open.
    nonisolated func openVolumes() -> (volumes: [AskScope.Volume], failedNumbers: [Int]) {
        var volumes: [AskScope.Volume] = []
        var failed: [Int] = []
        for entry in usable {
            guard let source = try? BookSource(bookUUID: entry.book.uuid, fileURL: entry.fileURL) else {
                failed.append(entry.number)
                continue
            }
            volumes.append(.earlier(source: source, bookNumber: entry.number))
        }
        return (volumes, failed)
    }

    /// Returns a narrowed resolution excluding volumes that failed to open so
    /// the button title and caption never claim an unreadable book will be searched.
    func dropping(failedNumbers newlyFailed: [Int]) -> AskSeriesResolution {
        guard !newlyFailed.isEmpty else { return self }
        let failedSet = Set(newlyFailed)
        return AskSeriesResolution(
            currentNumber: currentNumber,
            usable: usable.filter { !failedSet.contains($0.number) },
            missingNumbers: missingNumbers,
            failedNumbers: Array(Set(failedNumbers + newlyFailed)).sorted(),
        )
    }

    @MainActor
    static func resolve(
        for book: Book,
        app: AppModel?,
        local: LocalLibrary?,
    ) -> AskSeriesResolution {
        let catalogue = (app?.books ?? []) + (local?.books ?? [])
        guard !catalogue.isEmpty else { return .empty }

        let result = SeriesGroup.earlierBooks(for: book, in: catalogue) { candidate in
            onDeviceTextURL(for: candidate, app: app, local: local)
        }
        guard !result.usable.isEmpty else { return .empty }

        return AskSeriesResolution(
            currentNumber: result.currentNumber,
            usable: result.usable,
            missingNumbers: result.missing,
        )
    }

    /// Resolves the chapter heading for an `AskSource`, prefixing `"Book N · "`
    /// for citations from earlier volumes in `scope`.
    static func sourceHeading(
        for source: AskSource,
        in scope: AskScope?,
        currentBookTitle: (AskSource) -> String?,
    ) -> String? {
        guard let scope, scope.isSeries, scope.isEarlierBook(source.passage) else {
            return currentBookTitle(source)
        }
        guard let volume = scope.volume(for: source.passage.bookUUID) else {
            return "Earlier book · Section \(source.passage.spineIndex + 1)"
        }
        let bookPrefix = volume.numberLabel.map { "Book \($0)" } ?? "Earlier book"
        let chapter = chapterTitle(in: volume.source.package, spineIndex: source.passage.spineIndex)
        if let chapter, !chapter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(bookPrefix) · \(chapter)"
        }
        return "\(bookPrefix) · Section \(source.passage.spineIndex + 1)"
    }

    static func chapterTitle(in package: EPUBPackage, spineIndex: Int) -> String? {
        guard package.spine.indices.contains(spineIndex) else { return nil }
        let href = package.spine[spineIndex].href
        return package.navigation.first { nav in
            let navPath = nav.href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? nav.href
            return navPath == href
        }?.title
    }

    /// Picks the best on-device text edition for a server book, probing both
    /// `.readaloud` and `.ebook` directly (`AppModel.readingFormat(for:)`
    /// prefers `.readaloud` whenever aligned on Storyteller, even when only the
    /// `.ebook` edition is downloaded).
    static func downloadedTextURL(
        isDownloaded: (BookContentService.Format) -> Bool,
        localURL: (BookContentService.Format) -> URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
    ) -> URL? {
        for format in [BookContentService.Format.readaloud, .ebook] where isDownloaded(format) {
            let url = localURL(format)
            if fileExists(url.path) { return url }
        }
        return nil
    }

    @MainActor
    private static func onDeviceTextURL(
        for book: Book,
        app: AppModel?,
        local: LocalLibrary?,
    ) -> URL? {
        if book.isLocal {
            guard let local, !local.missingFiles.contains(book.uuid) else { return nil }
            let url = LocalBookFiles(bookUUID: book.uuid, root: local.root).epub
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        guard let app else { return nil }
        let directory = BookContentService.defaultDirectory()
        return downloadedTextURL(
            isDownloaded: { app.isDownloaded(book, format: $0) },
            localURL: { BookContentService.localURL(in: directory, bookUUID: book.uuid, format: $0) },
        )
    }
}
#endif
