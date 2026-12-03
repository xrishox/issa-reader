import Foundation
import GRDB
import IssaCore
import IssaEPUB
import IssaRender
import os

/// One book's searchable text, on disk, bounded by where the reader has got to.
///
/// A per-book SQLite file rather than rows in `LibraryStore`: the index is
/// derived, disposable and large (a novel is a few megabytes of passages and
/// their FTS index), it is deleted with the download, and keeping it out of the
/// catalogue means a rebuild can never corrupt the shelf. `<uuid>.sqlite` under
/// `StorageRoot/Ask`, excluded from backup for the same reason the books are:
/// it is rebuildable from a file the device already has.
///
/// An actor because the build is long and the reader may ask, cancel, ask again
/// and delete the book while it runs; serialising every touch of the file is
/// the cheapest way to make that safe. The per-chapter parsing itself is a
/// `nonisolated static` worker, so a 250,000-word book does not park on this
/// actor's executor while it inflates and parses.
public actor AskIndexStore {
    /// Where the index files live.
    public static func defaultDirectory() -> URL { StorageRoot.directory("Ask") }

    private let directory: URL
    /// Whether search-time front- and back-matter paratext filtering is active.
    /// Default off; toggled synchronously from Settings › Ask AI with zero index rebuild.
    private let paratextFilteringEnabled: OSAllocatedUnfairLock<Bool>
    /// Open handles, keyed by book, each remembering the file it was opened
    /// for. A reader asks several questions in a row about one book;
    /// re-opening the file each time is pure cost.
    private var open: [String: OpenIndex] = [:]

    /// Bounded in-memory cache of decoded span vectors so repeated questions
    /// against the same book skip SQLite BLOB decoding while keeping RAM capped
    /// across books on iPhone.
    private struct SpanCacheKey: Hashable {
        let bookUUID: String
        let modelID: String
    }

    private var spanVectorCache: [SpanCacheKey: [EmbeddedSpan]] = [:]
    private var spanCacheOrder: [SpanCacheKey] = []
    /// Default book cap keeps single-book RAM identical to upstream; raised
    /// transiently by `reserveSpanCache(books:)` during a series session and
    /// trimmed back on sheet dismiss or backgrounding.
    private static let defaultCachedSpanBooks = 2
    private static let maxCachedSpanBytes = 80_000_000
    private var spanCacheBookLimit = defaultCachedSpanBooks

    /// Books with an `ensureEmbeddings` pass currently in flight, mirroring
    /// `building` so a background indexing pass and a live question's inline
    /// catch-up never double-embed the same pending batch.
    private var embeddingInFlight: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// One cached handle, and which file on disk it is a handle *to*.
    ///
    /// The pair is the whole point. A `DatabaseQueue` holds a descriptor, and a
    /// descriptor outlives the name it was opened under: `build` publishes by
    /// renaming `<uuid>.building.sqlite` over `<uuid>.sqlite`, which unlinks
    /// the inode any handle opened beforehand is still pointing at. Keeping the
    /// identity beside the handle is what lets `queue(for:)` notice, and
    /// noticing is the difference between one stale read and every read for
    /// that book throwing `SQLite error 10: disk I/O error` until the next
    /// `prepare`.
    private struct OpenIndex {
        let queue: DatabaseQueue
        let identity: FileIdentity
        /// `nil` when classification has not yet succeeded or failed to decode,
        /// distinguishing "unclassified" from "classified with nothing to hide".
        var frontMatterSpines: FrontMatterClassifier.Classification?
    }

    /// Which file, as the file system means it — not which path.
    ///
    /// Device and inode together, because an inode number is only unique
    /// within a volume and the Ask directory is not promised to stay on one.
    struct FileIdentity: Equatable {
        let device: Int
        let inode: UInt64

        /// The file at this URL, or nil where there is none. One `stat`, which
        /// also answers the "does it exist" question `queue(for:)` used to ask
        /// separately.
        static func of(_ url: URL) -> FileIdentity? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let device = (attributes[.systemNumber] as? NSNumber)?.intValue
            else { return nil }
            return FileIdentity(device: device, inode: inode)
        }
    }

    public init(directory: URL? = nil, paratextFilteringEnabled: Bool = true) {
        self.directory = directory ?? Self.defaultDirectory()
        self.paratextFilteringEnabled = OSAllocatedUnfairLock(initialState: paratextFilteringEnabled)
    }

    /// Turns search-time paratext filtering on or off immediately, without
    /// rebuilding any index.
    public nonisolated func setParatextFilteringEnabled(_ enabled: Bool) {
        paratextFilteringEnabled.withLock { $0 = enabled }
    }

    // MARK: - Locations

    /// The one place an index file is named.
    ///
    /// The uuid is validated before it names anything, exactly as
    /// `BookContentService.localURL(in:bookUUID:format:)` explains: a catalogue
    /// entry whose uuid is `../../Library/Preferences/x` would otherwise choose
    /// the path this writes to. A malformed one is hashed rather than stripped,
    /// so it still names the same file every time without being able to escape
    /// the directory. `String.safePathComponent` is that rule, shared with every
    /// other place a book id names something on disk.
    public static func indexURL(in directory: URL, bookUUID: String) -> URL {
        directory.appending(path: "\(bookUUID.safePathComponent).sqlite")
    }

    static func buildingURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("building.sqlite")
    }

    /// SQLite's own names for what it keeps beside a database: `-wal` and
    /// `-shm` in WAL mode, `-journal` in the default one. They are the file's
    /// name with the suffix on the end — not a path extension, which would name
    /// `x.sqlite.wal` and delete a file that is never there.
    static let companionSuffixes = ["-wal", "-shm", "-journal"]

    /// `url` and every file SQLite may be keeping beside it.
    static func withCompanions(of url: URL) -> [URL] {
        [url] + companionSuffixes.map { URL(fileURLWithPath: url.path + $0) }
    }

    public nonisolated func indexURL(for bookUUID: String) -> URL {
        Self.indexURL(in: directory, bookUUID: bookUUID)
    }

    // MARK: - Preparing

    /// Makes sure the index for this book exists and describes the file on
    /// disk, building it if it does not.
    ///
    /// - Parameter progress: called on the caller's executor for each chapter,
    ///   so the sheet can say "Reading what you've read… 6 of 14" instead of
    ///   spinning for fifteen seconds on a long illustrated book.
    /// - Returns: whether a build actually ran, which is what the caller shows
    ///   a progress bar for.
    @discardableResult
    public func prepare(
        source: BookSource,
        progress: (@Sendable (AskPhase) -> Void)? = nil,
    ) async throws -> Bool {
        let uuid = source.bookUUID
        let url = indexURL(for: uuid)
        let key = source.indexKey

        while true {
            // `try?`, matching `isPrepared` below. A bare `try` threw straight
            // past the repair — and `queue(for:)` had already cached the handle
            // to the broken file, so the next attempt read the same broken
            // index and failed identically, for ever. A zero-length `.sqlite`
            // is the case: SQLite opens it happily as an empty database and
            // `storedKey` then throws "no such table: meta".
            if let queue = try? queue(for: uuid), (try? Self.storedKey(in: queue)) == key {
                try? ensureFrontMatterSpines(for: source, in: queue)
                return false
            }
            // One build per book at a time. Two name the same
            // `<uuid>.building.sqlite`, and this actor is reentrant at every
            // chapter: the second unlinked the first's open file, and whichever
            // finished first renamed the *other's* half-written file over the
            // index — so a question was answered from a fraction of the book —
            // or found its own gone and failed. The sheet's warm-up and a
            // question's own build meet exactly like that when the sheet is
            // opened while the book is still laying out. So a second caller
            // waits for the build in flight and then looks again: the index it
            // finds is the one it wanted, or that build failed or was
            // cancelled and this one runs.
            guard building[uuid] != nil else { break }
            try await waitForBuild(of: uuid)
        }

        // Stale, corrupt or absent — all three are the same repair. Claimed
        // before the first suspension, so nothing can slip in between the
        // check above and the build.
        open[uuid] = nil
        clearSpanCache(for: uuid)
        building[uuid] = [:]
        defer { finishBuild(of: uuid) }
        try await build(source: source, key: key, destination: url, progress: progress)
        // Opened here so a question asked immediately afterwards finds a handle
        // rather than silently retrieving nothing.
        _ = try queue(for: source.bookUUID)
        return true
    }

    /// Books with a build in flight, and whoever is waiting for it to end.
    ///
    /// The build belongs to the caller that started it, so its cancellation is
    /// still that caller's to make; a waiter only learns that it ended.
    private var building: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// Suspends until this book's build in flight ends, however it ends.
    ///
    /// Cancellable: a waiter whose own task is cancelled stops waiting at once
    /// and throws, rather than sitting out somebody else's build.
    private func waitForBuild(of uuid: String) async throws {
        let ticket = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Already over, or already cancelled: no reason to wait.
                guard building[uuid] != nil, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                building[uuid]?[ticket] = continuation
            }
        } onCancel: {
            Task { await self.stopWaiting(ticket, for: uuid) }
        }
        try Task.checkCancellation()
    }

    private func stopWaiting(_ ticket: UUID, for uuid: String) {
        building[uuid]?.removeValue(forKey: ticket)?.resume()
    }

    private func finishBuild(of uuid: String) {
        for waiter in (building.removeValue(forKey: uuid) ?? [:]).values { waiter.resume() }
    }

    /// Whether a usable, current index already exists — the question the sheet
    /// asks before deciding to show a progress bar at all.
    ///
    /// Read-only, which it once was not: it opened the file through a helper
    /// that also recorded the book as the one the store was answering about, so
    /// merely drawing a second book's suggestion chips redirected the first
    /// book's question. See `queue(for:)`.
    public func isPrepared(source: BookSource) -> Bool {
        guard let queue = try? queue(for: source.bookUUID) else { return false }
        return (try? Self.storedKey(in: queue)) == source.indexKey
    }

    /// Builds into `<uuid>.building.sqlite` and renames.
    ///
    /// Never into the live file: a build that is cancelled — the reader closes
    /// the sheet, iOS suspends the app, the book is deleted mid-parse — would
    /// otherwise leave a half-written index that looks current, and every later
    /// question would be answered from a fraction of the book with no sign that
    /// anything was wrong. The rename is atomic; either the whole index arrives
    /// or none of it does.
    private func build(
        source: BookSource,
        key: IndexKey,
        destination: URL,
        progress: (@Sendable (AskPhase) -> Void)?,
    ) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let building = Self.buildingURL(for: destination)
        try? FileManager.default.removeItem(at: building)

        let total = source.package.spine.count
        // Read once, off the package the caller already opened: the manifest
        // and the contents are parsed when the EPUB is opened, and asking per
        // chapter would build the same two sets fifteen times.
        let navigation = Navigation(package: source.package)
        do {
            let queue = try Self.openQueue(at: building)
            try Self.migrator.migrate(queue)

            for (index, item) in source.package.spine.enumerated() {
                // Between chapters, not inside one: a chapter is a few
                // milliseconds and a half-parsed one has nothing to keep.
                try Task.checkCancellation()
                progress?(.preparingIndex(done: index, total: total))

                let parsed = await Self.parsedChapter(
                    archive: source.package.archive, href: item.href, spineIndex: index,
                    navigation: navigation,
                )
                guard let parsed else { continue }
                try Self.insert(parsed, into: queue)
            }
            try Task.checkCancellation()
            _ = try Self.classifyAndStoreFrontMatter(package: source.package, in: queue)
            try Self.stamp(key, into: queue)
            // Close before renaming: SQLite keeps -wal and -shm beside the file
            // and a rename with the handle open strands them under the old name.
            try queue.close()
            progress?(.preparingIndex(done: total, total: total))
        } catch {
            for file in Self.withCompanions(of: building) {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: building, to: destination)
        Self.excludeFromBackup(destination)
        // The excluded count, because a landmarks parse that silently finds
        // nothing fails no test while still charging every reader a reindex —
        // this line is the only way to tell "shipped and working" from "shipped
        // and inert" on a device. And its share of the book, because the count
        // alone cannot tell six apparatus pages from six chapters, which is the
        // failure the size rule in `EPUBPackage.parseFrontMatter` exists for.
        IssaLog.info("ask index built", [
            "chapters": String(total),
            "frontMatter": String(navigation.frontMatter.count),
            "frontMatterShare": String(Self.frontMatterShare(of: source.package)),
        ])
    }

    /// How much of the book, by uncompressed bytes, the index left out as
    /// apparatus — a whole percent of the spine.
    ///
    /// A ratio and never the hrefs: publisher filenames carry the title, and
    /// this log is exported by the reader and pasted into an email. Bytes rather
    /// than documents because that is the quantity the rule reasons about — a
    /// book reporting 2 % has excluded its front matter and a book reporting
    /// 40 % has excluded its first act, and the two are the same count.
    static func frontMatterShare(of package: EPUBPackage) -> Int {
        let weights = package.spineWeights
        let total = weights.reduce(0, +)
        guard total > 0 else { return 0 }
        let excluded = zip(package.spine, weights)
            .filter { package.frontMatter.contains($0.0.href) }
            .reduce(0.0) { $0 + $1.1 }
        return Int((excluded / total * 100).rounded())
    }

    // MARK: - Chapter parsing

    /// What the book says about which of its documents are not story, so the
    /// index can leave them out.
    ///
    /// Every signal comes out of the OPF and the navigation document
    /// `EPUBPackage` has already parsed, so nothing here reads the archive.
    /// They are needed together because none alone covers a real book:
    /// Gutenberg declares a nav document and an NCX and puts *neither* in the
    /// spine, printing its contents table inside the header page instead — so
    /// the exact signal fires on nothing at all in either fixture, while the
    /// header page it misses is the one that was caught citing "CHAPTER XII.
    /// Alice's Evidence" as evidence.
    struct Navigation: Sendable {
        /// Archive paths the manifest declares as navigation. Exact, and
        /// skipped whole: a document that *is* the table of contents has no
        /// evidence anywhere in it.
        var documents: Set<String> = []
        /// The contents' own entry titles, which is what tells a list of
        /// chapter headings from a poem of equally short lines.
        var titles: [String] = []
        /// Archive paths the book's own landmarks or guide call apparatus. On a
        /// real novel this is what stops the dedication, the copyright notice
        /// and the acknowledgments being served to the model as story — sixteen
        /// such passages were measured reaching it, and it answered from them.
        var frontMatter: Set<String> = []

        init(package: EPUBPackage) {
            documents = package.navigationDocuments
            titles = package.navigation.map(\.title)
            frontMatter = package.frontMatter
        }

        init(
            documents: Set<String> = [], titles: [String] = [],
            frontMatter: Set<String> = [],
        ) {
            self.documents = documents
            self.titles = titles
            self.frontMatter = frontMatter
        }

        /// Whether this document contributes nothing to the index — because it
        /// *is* the navigation, or because the book calls it apparatus.
        func excludes(_ href: String) -> Bool {
            documents.contains(href) || frontMatter.contains(href)
        }
    }

    /// One chapter's passages and names.
    struct ParsedChapter: Sendable {
        var spineIndex: Int
        var href: String
        var length: Int
        var passages: [Passage]
        var names: [NameFinder.Name]
    }

    /// Parses one chapter off this actor.
    ///
    /// `nonisolated static` for the reason `ReaderModel.hits` gives: parsing
    /// every spine item of a novel on one actor's executor blocks everything
    /// else that actor owns, and none of this work touches the store's state.
    ///
    /// Parsed with `ArchiveImageSource` and a plain `ReaderStyle()`. The images
    /// are not decorative here: each plate contributes an object-replacement
    /// character and a newline to the rendered string, so a parse without them
    /// computes offsets that drift ahead of the reader's — and the reading
    /// boundary is a comparison of exactly those offsets. The style, by
    /// contrast, changes nothing in `.string`: typeface, size and spacing are
    /// attributes, so any `ReaderStyle` yields the same characters.
    /// The same parse, off this actor for real.
    ///
    /// `parseChapter` is `nonisolated`, but `build` called it *synchronously*
    /// from an isolated function, and a synchronous call does not hop anywhere
    /// — so every chapter of a 250,000-word book inflated, parsed and chunked
    /// inline on the store's own executor, which is the opposite of what both
    /// that function's doc and this type's header claim. The actor also has to
    /// answer `remove(bookUUID:)` when a download goes, and that call sat
    /// behind the whole build.
    ///
    /// `nonisolated async` runs on the global executor, so awaiting it is the
    /// hop. The suspension it adds is *between* chapters, where the loop
    /// already checks for cancellation: a `remove` arriving there deletes the
    /// `.building.sqlite` file, the rename that publishes the index then fails,
    /// and `prepare` reports a failed build — which is the same outcome as the
    /// cancellation the reader could have caused a line earlier, and not a
    /// half-written index, because nothing is published until the rename.
    nonisolated static func parsedChapter(
        archive: EPUBArchive, href: String, spineIndex: Int,
        navigation: Navigation = Navigation(),
    ) async -> ParsedChapter? {
        parseChapter(
            archive: archive, href: href, spineIndex: spineIndex, navigation: navigation,
        )
    }

    nonisolated static func parseChapter(
        archive: EPUBArchive, href: String, spineIndex: Int,
        navigation: Navigation = Navigation(),
    ) -> ParsedChapter? {
        let images = ArchiveImageSource(archive: archive)
        guard let data = try? archive.read(href),
              let parsed = try? HTMLContentParser(
                  style: ReaderStyle(), loadImage: { images.image(for: $0) },
              ).parse(xhtml: data, baseHref: href)
        else { return nil }

        let text = parsed.text.string
        // The row is still written, with its real length and no passages: the
        // chapter exists, the reader can be standing in it — a dedication is a
        // page they turn past — and it simply has nothing to retrieve. A
        // missing row would say the spine item does not exist, which is a
        // different and untrue thing.
        let passages = navigation.excludes(href) ? [] : PassageChunker.indexable(
            text: text, spineIndex: spineIndex, navigationTitles: navigation.titles,
        )
        return ParsedChapter(
            spineIndex: spineIndex,
            href: href,
            length: (text as NSString).length,
            passages: passages,
            // Only the people in the text that survived. A table of contents
            // introduces nobody — its names are chapter titles, and one of them
            // ("Alice's Evidence") would tell the boundary the reader had met
            // Alice on the contents page — and Gutenberg's credits block
            // introduces its transcribers, which is how "Who is David Widger?"
            // came to sit beside "Who is Alice?" under the question field.
            //
            // Filtered by where the *first* mention falls, not re-tagged over
            // each passage: `NLTagger` costs far more per call than per
            // character, and running it two dozen times a chapter to save one
            // row is the wrong trade on a 250,000-word book. The cost is that a
            // name introduced in the boilerplate loses this chapter's row
            // entirely — which for the author's name on a Gutenberg header page
            // is the outcome wanted anyway.
            names: NameFinder.names(in: text, spineIndex: spineIndex).filter { name in
                passages.contains { $0.start <= name.firstOffset && name.firstOffset < $0.end }
            },
        )
    }

    /// Writes one chapter's rows.
    ///
    /// Synchronous on purpose. GRDB gives `read` and `write` both a synchronous
    /// and an asynchronous overload, and inside an `async` function Swift picks
    /// the asynchronous one — which suspends in the middle of writing one
    /// chapter, where an actor is reentrant: a `remove(bookUUID:)` arriving
    /// there would delete the file this write is halfway through. A synchronous
    /// helper selects the synchronous overload, which is also what
    /// `LibraryStore` uses throughout.
    ///
    /// The loop around this does suspend, once per chapter, to parse the next
    /// one off the actor — but *between* chapters, next to the cancellation
    /// check, where a `remove` costs a failed rename and a build that reports
    /// itself failed rather than a half-written row. `parsedChapter` says so.
    private static func insert(_ chapter: ParsedChapter, into queue: DatabaseQueue) throws {
        try queue.write { db in try insert(chapter, into: db) }
    }

    /// Stamps the fingerprint, which is the last thing a build writes: until
    /// this row exists the file is not a current index, and `prepare` rebuilds.
    private static func stamp(_ key: IndexKey, into queue: DatabaseQueue) throws {
        try queue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta(key, value) VALUES ('indexKey', ?)",
                arguments: [key.storedValue],
            )
        }
    }

    static func insert(_ chapter: ParsedChapter, into db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO chapter(spineIndex, href, length) VALUES (?, ?, ?)",
            arguments: [chapter.spineIndex, chapter.href, chapter.length],
        )
        for passage in chapter.passages {
            try db.execute(
                sql: """
                    INSERT INTO passage(spineIndex, ordinal, start, end, words, text)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    passage.spineIndex, passage.ordinal, passage.start,
                    passage.end, passage.words, passage.text,
                ],
            )
        }
        for name in chapter.names {
            // Summed rather than replaced: a character appears in many chapters
            // and the suggestion chip wants the total, while `firstOffset` must
            // stay the earliest so the boundary can hide someone not yet met.
            //
            // `nameKey` is what "RYN" and "Ryn" have in common. Stored rather
            // than folded at query time so the grouping is indexed.
            try db.execute(
                sql: """
                    INSERT INTO name(name, nameKey, spineIndex, firstOffset, mentions)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                arguments: [
                    name.name, name.key, name.spineIndex, name.firstOffset, name.mentions,
                ],
            )
        }
    }

    // MARK: - Retrieval

    /// Passages matching these terms, from before the boundary and nowhere else.
    ///
    /// The boundary lives in the WHERE clause rather than in a filter after the
    /// fact, because a filter is a thing that can be forgotten at one call site.
    /// Two parts: every passage that ends at or before the position, and the one
    /// passage the position falls inside, truncated to the characters actually
    /// read. Nothing later in the book can match, whatever the query says.
    ///
    /// - Parameter bookUUID: which book to answer for. Named at every call
    ///   rather than remembered, for the reason `queue(for:)` gives.
    public func retrieve(
        terms: QueryTerms, in bookUUID: String, before boundary: ReadingBoundary, limit: Int = 40,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [RetrievedPassage] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return [] }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        return try Self.retrieve(
            terms: terms, before: boundary, limit: limit, excluding: hidden,
            bookUUID: bookUUID, in: queue,
        )
    }

    static func retrieve(
        terms: QueryTerms, before boundary: ReadingBoundary, limit: Int,
        excluding hidden: [Int] = [], bookUUID: String = "", in queue: DatabaseQueue,
    ) throws -> [RetrievedPassage] {
        // `FTSQuery.any`, not `FTS5Pattern(matchingAnyTokenIn:)`, which runs the
        // ASCII tokeniser over what it is handed: "jean'luc" went in as one
        // token and came out as `jean OR luc`, matching every paragraph with
        // either half in it. `FTSQuery` quotes each token, so a token carrying
        // an apostrophe or a hyphen is a phrase rather than an accident.
        guard let pattern = FTSQuery.any(terms.searchTokens) else { return [] }
        return try passages(
            matching: pattern, before: boundary, order: .relevance, limit: limit,
            excluding: hidden, bookUUID: bookUUID, in: queue,
        )
    }

    /// Every passage matching this pattern from before the boundary, in the
    /// order the caller needs them.
    ///
    /// The public face of `bounded(_:before:order:limit:in:)`, which every read
    /// of a passage in this file goes through — the search, the recap and the
    /// unmet-word probe — so the boundary clause and the truncation of the
    /// straddling passage exist in exactly one place. A second copy of them is
    /// a second thing that can be got wrong, and getting it wrong shows the
    /// reader a page they have not read.
    public func passages(
        matching pattern: FTS5Pattern,
        in bookUUID: String,
        before boundary: ReadingBoundary,
        order: PassageOrder = .relevance,
        limit: Int,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [RetrievedPassage] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return [] }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        return try Self.passages(
            matching: pattern, before: boundary, order: order, limit: limit,
            excluding: hidden, bookUUID: bookUUID, in: queue,
        )
    }

    static func passages(
        matching pattern: FTS5Pattern,
        before boundary: ReadingBoundary,
        order: PassageOrder,
        limit: Int,
        excluding hidden: [Int] = [],
        bookUUID: String = "",
        in queue: DatabaseQueue,
    ) throws -> [RetrievedPassage] {
        try queue.read { db in
            try bounded(
                pattern, before: boundary, order: Scan(order), limit: limit,
                excluding: hidden, bookUUID: bookUUID, in: db,
            )
        }
    }

    /// The reading boundary, as SQL: everything in an earlier spine item, and
    /// in the reader's own spine item whatever starts before their offset,
    /// minus any front-matter spine items the reader has moved past and any
    /// classified back-matter spine items.
    ///
    /// The top spoiler invariant, written once. The passage queries and the
    /// name table both read it — the name table with its first mention in
    /// place of a passage's start, which is the same question asked of a
    /// person rather than a paragraph. Binds `:spine` and `:offset`.
    static func readClause(spine: String, offset: String, excluding hidden: [Int] = []) -> String {
        let upper = "(\(spine) < :spine OR (\(spine) = :spine AND \(offset) < :offset))"
        guard !hidden.isEmpty else { return upper }
        // Integers only, so nothing to quote. `hidden` holds front-matter
        // spines strictly behind the reader (so a reader standing inside a
        // front introduction can still ask about it) plus back-matter spines.
        let list = hidden.map(String.init).joined(separator: ",")
        return "(\(upper) AND \(spine) NOT IN (\(list)))"
    }

    /// The orders a bounded read can come back in: the two a caller can ask
    /// for, and the recap's newest-first, which is how it takes the *last*
    /// passages before the boundary under a `LIMIT`.
    enum Scan {
        case relevance, bookOrder, newestFirst

        init(_ order: PassageOrder) {
            switch order {
            case .relevance: self = .relevance
            case .bookOrder: self = .bookOrder
            case .newestFirst: self = .newestFirst
            }
        }

        var clause: String {
            switch self {
            case .relevance: PassageOrder.relevance.clause
            case .bookOrder: PassageOrder.bookOrder.clause
            case .newestFirst: "passage.spineIndex DESC, passage.ordinal DESC"
            }
        }

        var score: String {
            switch self {
            case .relevance: PassageOrder.relevance.score
            case .bookOrder, .newestFirst: "0.0"
            }
        }
    }

    /// The one bounded read of the passage table.
    ///
    /// `readClause` decides which rows come back and `truncated` cuts the one
    /// the reader is standing in, and nothing in this file reads a passage any
    /// other way: the search, the recap (no pattern) and the unmet-word probe
    /// (`.bookOrder`, limit 1) are all this. Cached, because the probe runs it
    /// once per word of a question and an answer.
    ///
    /// - Parameter pattern: nil for every passage, which is a recap.
    static func bounded(
        _ pattern: FTS5Pattern?, before boundary: ReadingBoundary, order: Scan, limit: Int,
        excluding hidden: [Int] = [], bookUUID: String = "", in db: Database,
    ) throws -> [RetrievedPassage] {
        precondition(pattern != nil || order != .relevance, "bm25 needs a pattern")
        let matching = pattern == nil ? "" : """
            JOIN passage_fts ON passage_fts.rowid = passage.rowid
            WHERE passage_fts MATCH :pattern AND
            """
        let statement = try db.cachedStatement(sql: """
            SELECT passage.spineIndex AS spineIndex, passage.ordinal AS ordinal,
                   passage.start AS start, passage.end AS end,
                   passage.words AS words, passage.text AS text,
                   \(order.score) AS score
            FROM passage
            \(pattern == nil ? "WHERE" : matching)
              \(readClause(spine: "passage.spineIndex", offset: "passage.start", excluding: hidden))
            ORDER BY \(order.clause)
            LIMIT :limit
            """)
        var arguments: StatementArguments = [
            "spine": boundary.spineIndex, "offset": boundary.charOffset, "limit": limit,
        ]
        if let pattern { arguments += ["pattern": pattern] }
        return try Row.fetchAll(statement, arguments: arguments)
            .compactMap { truncated($0, at: boundary, bookUUID: bookUUID) }
    }

    /// Turns a row into a passage, cutting the straddling one to what has
    /// actually been read.
    ///
    /// `start < :offset` in `readClause` is the whole boundary: `start` is
    /// always below `end`, so it admits exactly the passages that end at or
    /// before the position plus the single one the position falls inside, and
    /// nothing later in the book whatever the query says. That one is then cut
    /// here to `offset - start` UTF-16 units — measured against the same
    /// rendered string the reader's page was laid out from, which is why the
    /// index parses with `ArchiveImageSource`. A passage cut to nothing is
    /// dropped rather than sent empty.
    static func truncated(
        _ row: Row, at boundary: ReadingBoundary, bookUUID: String = "",
    ) -> RetrievedPassage? {
        let spineIndex: Int = row["spineIndex"]
        let start: Int = row["start"]
        let end: Int = row["end"]
        let text: String = row["text"]
        let passage = Passage(
            spineIndex: spineIndex, ordinal: row["ordinal"],
            start: start, end: end, words: row["words"], text: text,
            bookUUID: bookUUID,
        )
        guard spineIndex == boundary.spineIndex, end > boundary.charOffset else {
            return RetrievedPassage(passage: passage, bm25: row["score"] ?? 0, isTruncated: false)
        }
        let visible = boundary.charOffset - start
        let stored = text as NSString
        guard visible > 0 else { return nil }
        let cut = stored.substring(to: min(visible, stored.length))
        guard !cut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var truncatedPassage = passage
        truncatedPassage.text = cut
        truncatedPassage.end = boundary.charOffset
        truncatedPassage.words = PassageChunker.wordCount(cut)
        return RetrievedPassage(
            passage: truncatedPassage, bm25: row["score"] ?? 0, isTruncated: true,
        )
    }

    /// The last passages before the boundary, for a "what has happened so far"
    /// question, which has no search terms to match on.
    ///
    /// `limit` has no default on purpose. It had one of six, and the recap
    /// branch of `AskRetriever` quietly took it while every other branch was
    /// being tuned — so a caller that forgets the excerpt count now fails to
    /// compile rather than silently answering with a stale one.
    public func recapPassages(
        in bookUUID: String, before boundary: ReadingBoundary, limit: Int,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [RetrievedPassage] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return [] }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        return try Self.recapPassages(
            before: boundary, limit: limit, excluding: hidden, bookUUID: bookUUID, in: queue,
        )
    }

    // MARK: - Semantic Span Storage

    /// Which part of a book's `embed_span` table a single embedding burst targets.
    public enum EmbeddingScope: Sendable, Equatable {
        /// Tier 1 catch-up: spans in chapters up to and including `spineIndex`.
        case upToSpine(Int)
        /// Tier 2 quiet look-ahead: unread chapters strictly after `spineIndex`.
        case afterSpine(Int)
        /// All pending spans in book order.
        case all
    }

    /// Creates the optional `embed_span` sidecar table lazily rather than inside
    /// `migrator` (`v1`/`v2`) so upgrading the app does not bump
    /// `IndexKey.currentSchemaVersion` and force every reader to re-parse all
    /// already-indexed EPUBs when they haven't downloaded the search model.
    private static func ensureEmbedSpanTable(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS embed_span (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                spineIndex INTEGER NOT NULL,
                spanOrdinal INTEGER NOT NULL,
                startOrdinal INTEGER NOT NULL,
                endOrdinal INTEGER NOT NULL,
                startOffset INTEGER NOT NULL,
                endOffset INTEGER NOT NULL,
                model TEXT NOT NULL,
                vec BLOB,
                UNIQUE(spineIndex, spanOrdinal, model)
            )
            """)
        try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS embed_span_pos
            ON embed_span(model, spineIndex, startOffset)
            """)
        try db.execute(sql: """
            CREATE INDEX IF NOT EXISTS embed_span_pending
            ON embed_span(model, spineIndex, spanOrdinal)
            WHERE vec IS NULL
            """)
    }

    /// Groups existing ~85-word `passage` rows into non-overlapping ~175–250 word
    /// `embed_span` pointers (idempotent; `vec` remains NULL until embedded).
    /// Checks with a cheap read first so already-populated books do not open a
    /// SQLite write transaction on every batch.
    private static func populateEmbedSpans(modelID: String, in queue: DatabaseQueue) throws {
        let alreadyReady: Bool = try queue.read { db in
            guard try db.tableExists("embed_span") else { return false }
            let existing = try Int.fetchOne(
                db, sql: "SELECT 1 FROM embed_span WHERE model = ? LIMIT 1", arguments: [modelID],
            )
            return existing != nil
        }
        if alreadyReady { return }

        try queue.write { db in
            try ensureEmbedSpanTable(in: db)
            let existing = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM embed_span WHERE model = ?", arguments: [modelID],
            ) ?? 0
            if existing > 0 { return }

            let rows = try Row.fetchAll(db, sql: """
                SELECT spineIndex, ordinal, start, end, words
                FROM passage
                ORDER BY spineIndex, ordinal
                """)
            guard !rows.isEmpty else { return }

            var currentSpine = -1
            var spanOrdinal = 0
            var groupStartOrdinal = 0
            var groupEndOrdinal = 0
            var groupStartOffset = 0
            var groupEndOffset = 0
            var groupWords = 0
            var hasGroup = false

            func flushGroup() throws {
                guard hasGroup else { return }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO embed_span(
                        spineIndex, spanOrdinal, startOrdinal, endOrdinal,
                        startOffset, endOffset, model, vec
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, NULL)
                    """, arguments: [
                        currentSpine, spanOrdinal, groupStartOrdinal, groupEndOrdinal,
                        groupStartOffset, groupEndOffset, modelID,
                    ])
                spanOrdinal += 1
                hasGroup = false
                groupWords = 0
            }

            for row in rows {
                let spineIndex: Int = row["spineIndex"]
                let ordinal: Int = row["ordinal"]
                let startOffset: Int = row["start"]
                let endOffset: Int = row["end"]
                let words: Int = row["words"]

                if spineIndex != currentSpine {
                    try flushGroup()
                    currentSpine = spineIndex
                    spanOrdinal = 0
                }
                if !hasGroup {
                    groupStartOrdinal = ordinal
                    groupEndOrdinal = ordinal
                    groupStartOffset = startOffset
                    groupEndOffset = endOffset
                    groupWords = words
                    hasGroup = true
                } else if groupWords + words <= SemanticRetriever.Limits.spanMaxWords
                    || groupWords < SemanticRetriever.Limits.spanMinWords {
                    groupEndOrdinal = ordinal
                    groupEndOffset = endOffset
                    groupWords += words
                } else {
                    try flushGroup()
                    groupStartOrdinal = ordinal
                    groupEndOrdinal = ordinal
                    groupStartOffset = startOffset
                    groupEndOffset = endOffset
                    groupWords = words
                    hasGroup = true
                }
            }
            try flushGroup()
        }
    }

    private struct PendingSpan: Sendable {
        let id: Int64
        let text: String
    }

    private static func nextPendingSpans(
        modelID: String, scope: EmbeddingScope, limit: Int,
        excluding hidden: [Int] = [], in queue: DatabaseQueue,
    ) throws -> [PendingSpan] {
        try queue.read { db in
            guard try db.tableExists("embed_span") else { return [] }
            let predicate: String
            var args: [any DatabaseValueConvertible] = [modelID]
            switch scope {
            case let .upToSpine(upToSpine):
                predicate = " AND spineIndex <= ?"
                args.append(upToSpine)
            case let .afterSpine(afterSpine):
                predicate = " AND spineIndex > ?"
                args.append(afterSpine)
            case .all:
                predicate = ""
            }
            let exclusion = hidden.isEmpty ? ""
                : " AND spineIndex NOT IN (\(hidden.map(String.init).joined(separator: ",")))"
            args.append(limit)
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, spineIndex, startOrdinal, endOrdinal
                FROM embed_span
                WHERE model = ? AND vec IS NULL\(predicate)\(exclusion)
                ORDER BY spineIndex, spanOrdinal
                LIMIT ?
                """, arguments: StatementArguments(args))
            var pending: [PendingSpan] = []
            pending.reserveCapacity(rows.count)
            for row in rows {
                let id: Int64 = row["id"]
                let spineIndex: Int = row["spineIndex"]
                let startOrdinal: Int = row["startOrdinal"]
                let endOrdinal: Int = row["endOrdinal"]
                let texts = try String.fetchAll(db, sql: """
                    SELECT text FROM passage
                    WHERE spineIndex = ? AND ordinal >= ? AND ordinal <= ?
                    ORDER BY ordinal
                    """, arguments: [spineIndex, startOrdinal, endOrdinal])
                let joined = texts
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                pending.append(PendingSpan(id: id, text: joined))
            }
            return pending
        }
    }

    /// Stores a batch's vectors, and marks the spans it set aside.
    ///
    /// A span set aside takes a zero-length BLOB. That is not NULL, so the
    /// span is no longer pending and counts as done in `embeddingProgress`;
    /// and it decodes to no vector at all, so `embeddedSpans` leaves it out.
    /// It is simply never searched by meaning, as it would not have been.
    private static func saveSpanVectors(
        _ batch: [(Int64, [Float])], settingAside setAside: [Int64] = [], in queue: DatabaseQueue,
    ) throws {
        try queue.write { db in
            for (id, vector) in batch {
                try db.execute(
                    sql: "UPDATE embed_span SET vec = ? WHERE id = ?",
                    arguments: [EmbeddingMath.encodeFloat32(vector), id],
                )
            }
            for id in setAside {
                try db.execute(sql: "UPDATE embed_span SET vec = zeroblob(0) WHERE id = ?", arguments: [id])
            }
        }
    }

    /// A sentence any working embedder can embed. Asked only when a batch
    /// gives no other sign of whether the model itself is in order.
    static let embeddingControlText = "The quick brown fox jumps over the lazy dog."

    private struct BatchOutcome {
        var vectors: [(Int64, [Float])] = []
        /// Spans that failed twice while the model was shown to work.
        var setAside: [Int64] = []
    }

    /// Embeds a batch, and decides what to do about a span the model cannot
    /// embed.
    ///
    /// Without this, one such span held up its book for good. The embedder
    /// fails a whole batch for one bad span, the batch was never stored, and
    /// the same spans came back first on every later pass; nothing after them
    /// was ever indexed, and a question past that point quietly went without
    /// the search model.
    ///
    /// So a span that fails in its batch is asked again on its own, and one
    /// that fails again is set aside, but only when something has shown the
    /// model itself to be working: another span of this batch, or else
    /// `embeddingControlText`. When nothing has, the fault is the model's (it
    /// was unloaded mid-batch, say, or its files have gone), every span is
    /// left pending for a later pass, and the first error is thrown as before.
    private static func embedSettling(
        _ batch: [PendingSpan], with embedder: any EmbeddingModel,
    ) async throws -> BatchOutcome {
        var outcome = BatchOutcome()
        var doubtful: [PendingSpan] = []
        var firstError: (any Error)?
        do {
            let vectors = try await embedder.embed(batch.map(\.text), mode: .document)
            // A reply of the wrong length cannot be matched to its spans.
            guard vectors.count == batch.count else { return outcome }
            for (span, vector) in zip(batch, vectors) {
                if EmbeddingMath.isValidVector(vector) {
                    outcome.vectors.append((span.id, vector))
                } else {
                    doubtful.append(span)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            firstError = error
            doubtful = batch
        }
        guard !doubtful.isEmpty else { return outcome }

        var failedTwice: [PendingSpan] = []
        for span in doubtful {
            try Task.checkCancellation()
            do {
                let reply = try await embedder.embed([span.text], mode: .document)
                if reply.count == 1, EmbeddingMath.isValidVector(reply[0]) {
                    outcome.vectors.append((span.id, reply[0]))
                } else {
                    failedTwice.append(span)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedTwice.append(span)
            }
        }
        guard !failedTwice.isEmpty else { return outcome }

        var modelWorks = !outcome.vectors.isEmpty
        if !modelWorks {
            try Task.checkCancellation()
            do {
                let control = try await embedder.embed([embeddingControlText], mode: .document)
                modelWorks = control.count == 1 && EmbeddingMath.isValidVector(control[0])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                modelWorks = false
            }
        }
        if modelWorks {
            outcome.setAside = failedTwice.map(\.id)
        } else if let firstError {
            throw firstError
        }
        return outcome
    }

    /// Returns `(embedded, total)` span counts for `bookUUID` (optionally up to
    /// `upToSpine`). When `ensureSpans` is true, populates the lightweight
    /// `embed_span` pointer rows first if absent (pure SQL, no inference).
    public func embeddingProgress(
        in bookUUID: String,
        modelID: String,
        upToSpine: Int? = nil,
        ensureSpans: Bool = false,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> (embedded: Int, total: Int) {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return (0, 0) }
        if ensureSpans {
            try Self.populateEmbedSpans(modelID: modelID, in: queue)
        }
        let hidden = upToSpine.map {
            hiddenFrontMatter(
                in: bookUUID, beforeSpine: $0, skipsParatext: skipsParatext,
                extraHiddenSpines: extraHiddenSpines,
            )
        } ?? allHiddenParatext(
            in: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        )
        let exclusion = hidden.isEmpty ? ""
            : " AND spineIndex NOT IN (\(hidden.map(String.init).joined(separator: ",")))"
        return try queue.read { db in
            guard try db.tableExists("embed_span") else { return (0, 0) }
            let total: Int
            let done: Int
            if let upToSpine {
                total = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM embed_span WHERE model = ? AND spineIndex <= ?\(exclusion)",
                    arguments: [modelID, upToSpine],
                ) ?? 0
                done = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM embed_span WHERE model = ? AND spineIndex <= ? AND vec IS NOT NULL\(exclusion)",
                    arguments: [modelID, upToSpine],
                ) ?? 0
            } else {
                total = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM embed_span WHERE model = ?\(exclusion)",
                    arguments: [modelID],
                ) ?? 0
                done = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM embed_span WHERE model = ? AND vec IS NOT NULL\(exclusion)",
                    arguments: [modelID],
                ) ?? 0
            }
            return (done, total)
        }
    }

    /// Embeds at most one micro-batch (`maxSpans`) for `scope` and releases the
    /// per-book `embeddingInFlight` lock immediately afterward, so scheduler
    /// cooldown sleeps never block live Ask catch-up. Verifies file identity
    /// across the `await embedder.embed(...)` suspension so an index rebuild
    /// mid-batch can never write vectors to mismatched row IDs.
    ///
    /// - Returns: how many spans the batch settled: embedded, or set aside as
    ///   ones the model cannot embed (`embedSettling`). Zero when nothing is
    ///   pending, or nothing could be settled.
    @discardableResult
    public func embedNextBatch(
        in bookUUID: String,
        embedder: any EmbeddingModel,
        scope: EmbeddingScope = .all,
        maxSpans: Int = SemanticRetriever.Limits.indexingBatchSize,
    ) async throws -> Int {
        while embeddingInFlight[bookUUID] != nil {
            try await waitForEmbedding(of: bookUUID)
        }
        embeddingInFlight[bookUUID] = [:]
        defer { finishEmbedding(of: bookUUID) }

        try Task.checkCancellation()
        guard let activeQueue = try queue(for: bookUUID),
              let expectedIdentity = open[bookUUID]?.identity
        else { return 0 }

        try Self.populateEmbedSpans(modelID: embedder.modelID, in: activeQueue)
        let hidden: [Int] = switch scope {
        case let .upToSpine(upToSpine):
            hiddenFrontMatter(in: bookUUID, beforeSpine: upToSpine)
        case .afterSpine, .all:
            allHiddenParatext(in: bookUUID)
        }
        let batch = try Self.nextPendingSpans(
            modelID: embedder.modelID, scope: scope, limit: max(1, maxSpans),
            excluding: hidden, in: activeQueue,
        )
        if batch.isEmpty { return 0 }

        // Inference suspends off-lock. A span the model cannot embed is set
        // aside there, so it does not come back first on every later pass.
        let outcome = try await Self.embedSettling(batch, with: embedder)
        guard !outcome.vectors.isEmpty || !outcome.setAside.isEmpty else { return 0 }

        // Re-check file identity so a concurrent index rebuild (new inode) never
        // receives vectors computed against the replaced database's row IDs.
        if let writeQueue = try queue(for: bookUUID),
           open[bookUUID]?.identity == expectedIdentity {
            try Self.saveSpanVectors(outcome.vectors, settingAside: outcome.setAside, in: writeQueue)
            removeSpanCacheEntry(SpanCacheKey(bookUUID: bookUUID, modelID: embedder.modelID))
            if !outcome.setAside.isEmpty {
                IssaLog.info("ask embedding spans set aside", [
                    "model": embedder.modelID,
                    "count": String(outcome.setAside.count),
                ])
            }
            return outcome.vectors.count + outcome.setAside.count
        }
        return 0
    }

    /// Crash-safe, deduplicated, resumable embedding builder. Loops over
    /// `embedNextBatch` until `upToSpine` is embedded, `shouldContinue` returns
    /// false, or the task is cancelled.
    @discardableResult
    public func ensureEmbeddings(
        in bookUUID: String,
        embedder: any EmbeddingModel,
        upToSpine: Int? = nil,
        batchSize: Int = SemanticRetriever.Limits.indexingBatchSize,
        shouldContinue: (@Sendable () -> Bool)? = nil,
    ) async throws -> Int {
        let scope: EmbeddingScope = upToSpine.map(EmbeddingScope.upToSpine) ?? .all
        var totalWritten = 0
        while true {
            try Task.checkCancellation()
            if let shouldContinue, !shouldContinue() { break }
            let written = try await embedNextBatch(
                in: bookUUID,
                embedder: embedder,
                scope: scope,
                maxSpans: batchSize,
            )
            if written == 0 { break }
            totalWritten += written
            try Task.checkCancellation()
        }
        return totalWritten
    }

    private func waitForEmbedding(of bookUUID: String) async throws {
        let ticket = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard embeddingInFlight[bookUUID] != nil, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                embeddingInFlight[bookUUID]?[ticket] = continuation
            }
        } onCancel: {
            Task { await self.stopWaitingForEmbedding(ticket, for: bookUUID) }
        }
        try Task.checkCancellation()
    }

    private func stopWaitingForEmbedding(_ ticket: UUID, for bookUUID: String) {
        embeddingInFlight[bookUUID]?.removeValue(forKey: ticket)?.resume()
    }

    private func finishEmbedding(of bookUUID: String) {
        for waiter in (embeddingInFlight.removeValue(forKey: bookUUID) ?? [:]).values {
            waiter.resume()
        }
    }

    /// Bounded read of embedded spans strictly behind `boundary`, with a
    /// bounded two-book in-memory cache so `SemanticRetriever` can score off
    /// this actor's executor.
    public func embeddedSpans(
        in bookUUID: String,
        modelID: String,
        before boundary: ReadingBoundary,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [EmbeddedSpan] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return [] }
        let cacheKey = SpanCacheKey(bookUUID: bookUUID, modelID: modelID)
        let allSpans: [EmbeddedSpan]
        if let cached = spanVectorCache[cacheKey] {
            touchSpanCacheKey(cacheKey)
            allSpans = cached
        } else {
            let loaded: [EmbeddedSpan] = try queue.read { db in
                guard try db.tableExists("embed_span") else { return [] }
                let rows = try Row.fetchAll(db, sql: """
                    SELECT spineIndex, spanOrdinal, startOrdinal, endOrdinal, startOffset, endOffset, vec
                    FROM embed_span
                    WHERE model = ? AND vec IS NOT NULL
                    ORDER BY spineIndex, spanOrdinal
                    """, arguments: [modelID])
                return rows.compactMap { row -> EmbeddedSpan? in
                    guard let data: Data = row["vec"] else { return nil }
                    let vector = EmbeddingMath.decodeFloat32(data)
                    guard !vector.isEmpty else { return nil }
                    return EmbeddedSpan(
                        spineIndex: row["spineIndex"],
                        spanOrdinal: row["spanOrdinal"],
                        startOrdinal: row["startOrdinal"],
                        endOrdinal: row["endOrdinal"],
                        startOffset: row["startOffset"],
                        endOffset: row["endOffset"],
                        vector: vector,
                    )
                }
            }
            storeSpanCache(loaded, for: cacheKey)
            allSpans = loaded
        }

        let hidden = Set(hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        ))
        return allSpans.filter {
            !hidden.contains($0.spineIndex)
                && ($0.spineIndex < boundary.spineIndex
                    || ($0.spineIndex == boundary.spineIndex && $0.startOffset < boundary.charOffset))
        }
    }

    /// Reconstructs passage text for selected semantic spans through the exact
    /// same `readClause` and UTF-16 `truncated` barrier as keyword retrieval.
    public func reconstructSpans(
        _ selected: [(span: EmbeddedSpan, priority: Int)],
        in bookUUID: String,
        before boundary: ReadingBoundary,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [PassageRanker.Ranked] {
        guard !selected.isEmpty,
              let queue = try queue(
                  for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
              )
        else { return [] }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        return try queue.read { db in
            var result: [PassageRanker.Ranked] = []
            result.reserveCapacity(selected.count)
            for item in selected {
                let span = item.span
                let rows = try Row.fetchAll(db, sql: """
                    SELECT spineIndex, ordinal, start, end, words, text, 0.0 AS score
                    FROM passage
                    WHERE spineIndex = :sp AND ordinal >= :sOrd AND ordinal <= :eOrd
                      AND \(Self.readClause(spine: "spineIndex", offset: "start", excluding: hidden))
                    ORDER BY ordinal
                    """, arguments: [
                        "sp": span.spineIndex, "sOrd": span.startOrdinal, "eOrd": span.endOrdinal,
                        "spine": boundary.spineIndex, "offset": boundary.charOffset,
                    ])
                let parts = rows.compactMap { Self.truncated($0, at: boundary, bookUUID: bookUUID) }
                guard !parts.isEmpty else { continue }
                let joinedText = parts
                    .map { $0.passage.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                guard !joinedText.isEmpty else { continue }
                guard let firstPassage = parts.first?.passage, let lastPassage = parts.last?.passage else {
                    continue
                }
                let spanPassage = Passage(
                    spineIndex: span.spineIndex,
                    ordinal: firstPassage.ordinal,
                    start: firstPassage.start,
                    end: lastPassage.end,
                    words: PassageChunker.wordCount(joinedText),
                    text: joinedText,
                    bookUUID: bookUUID,
                )
                let retrieved = RetrievedPassage(
                    passage: spanPassage,
                    bm25: 0,
                    isTruncated: parts.contains(where: \.isTruncated),
                )
                result.append(PassageRanker.Ranked(retrieved: retrieved, priority: item.priority))
            }
            return result
        }
    }

    /// Drops all decoded span vectors from memory (called on memory warnings
    /// and when backgrounding with no active Ask job).
    public func clearAllSpanCaches() {
        spanVectorCache.removeAll()
        spanCacheOrder.removeAll()
        spanCacheBookLimit = Self.defaultCachedSpanBooks
    }

    /// Raises the span vector cache book limit for an active series session
    /// (bounded by `maxCachedSpanBytes`), avoiding per-question BLOB re-decoding.
    public func reserveSpanCache(books: Int) {
        spanCacheBookLimit = min(max(books, Self.defaultCachedSpanBooks), 16)
    }

    /// Trims decoded span vectors back to the idle single-book cap when an Ask
    /// sheet closes or finishes in the background.
    public func trimSpanCache() {
        spanCacheBookLimit = Self.defaultCachedSpanBooks
        while spanVectorCache.count > spanCacheBookLimit, let oldest = spanCacheOrder.first {
            spanCacheOrder.removeFirst()
            spanVectorCache.removeValue(forKey: oldest)
        }
    }

    private func storeSpanCache(_ spans: [EmbeddedSpan], for key: SpanCacheKey) {
        spanVectorCache[key] = spans
        touchSpanCacheKey(key)
        var totalBytes = spanVectorCache.values.reduce(0) { sum, list in
            sum + list.reduce(0) { $0 + $1.vector.count * MemoryLayout<Float>.stride }
        }
        while (spanVectorCache.count > spanCacheBookLimit
               || (totalBytes > Self.maxCachedSpanBytes && spanVectorCache.count > Self.defaultCachedSpanBooks)),
              let oldest = spanCacheOrder.first, oldest != key {
            spanCacheOrder.removeFirst()
            if let removed = spanVectorCache.removeValue(forKey: oldest) {
                totalBytes -= removed.reduce(0) { $0 + $1.vector.count * MemoryLayout<Float>.stride }
            }
        }
    }

    private func touchSpanCacheKey(_ key: SpanCacheKey) {
        if let index = spanCacheOrder.firstIndex(of: key) {
            spanCacheOrder.remove(at: index)
        }
        spanCacheOrder.append(key)
    }

    private func removeSpanCacheEntry(_ key: SpanCacheKey) {
        spanVectorCache.removeValue(forKey: key)
        if let index = spanCacheOrder.firstIndex(of: key) {
            spanCacheOrder.remove(at: index)
        }
    }

    private func clearSpanCache(for bookUUID: String) {
        spanVectorCache = spanVectorCache.filter { $0.key.bookUUID != bookUUID }
        spanCacheOrder.removeAll { $0.bookUUID == bookUUID }
    }

    static func recapPassages(
        before boundary: ReadingBoundary, limit: Int,
        excluding hidden: [Int] = [], bookUUID: String = "", in queue: DatabaseQueue,
    ) throws -> [RetrievedPassage] {
        try queue.read { db in
            // Back into reading order: a recap read backwards is a worse recap.
            try bounded(
                nil, before: boundary, order: .newestFirst, limit: limit,
                excluding: hidden, bookUUID: bookUUID, in: db,
            )
                .sorted { ($0.passage.spineIndex, $0.passage.ordinal)
                    < ($1.passage.spineIndex, $1.passage.ordinal) }
        }
    }

    private static let nonStoryTailPrefixes: [String] = [
        "appendix", "appendices", "glossary", "afterword", "author's note",
        "authors note", "acknowledgment", "acknowledgement", "ars arcanum",
        "terminology", "endnote", "dramatis personae", "newbery",
        "about the book", "a guide for", "discussion guide",
    ]

    private static func isNonStoryTailHeading(_ raw: String) -> Bool {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
        return nonStoryTailPrefixes.contains { trimmed.hasPrefix($0) }
    }

    /// Trailing passages of the last substantial story chapter of a finished
    /// book (strictly before any detected back-matter or appendix spine,
    /// preserving real epilogues >= 300 words).
    public func lastStoryRecapPassages(
        in bookUUID: String, limit: Int, skipsParatext: Bool? = true,
        extraHiddenSpines: Set<Int>? = nil,
        package: EPUBPackage? = nil,
    ) throws -> [RetrievedPassage] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return [] }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: .endOfBook, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        let firstBack = open[bookUUID]?.frontMatterSpines?.back.min()
        var maxSpine = firstBack.map { $0 - 1 } ?? ReadingBoundary.endOfBook.spineIndex
        if let package {
            let scanStart = FrontMatterClassifier.backScanStart(weights: package.spineWeights)
            let indexByHref = Dictionary(
                package.spine.enumerated().map { ($0.element.href, $0.offset) },
                uniquingKeysWith: { first, _ in first },
            )
            for item in package.navigation where Self.isNonStoryTailHeading(item.title) {
                let baseHref = item.href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? item.href
                if let spine = indexByHref[baseHref], spine >= scanStart, spine <= maxSpine {
                    maxSpine = spine - 1
                }
            }
        }
        guard maxSpine >= 0 else { return [] }
        let upperBoundary = ReadingBoundary(spineIndex: maxSpine, charOffset: .max)
        let tailScanStart = package.map { FrontMatterClassifier.backScanStart(weights: $0.spineWeights) } ?? 0
        let lastStorySpine: Int? = try queue.read { db in
            let clause = Self.readClause(spine: "spineIndex", offset: "start", excluding: hidden)
            let rows = try Row.fetchAll(db, sql: """
                SELECT spineIndex, SUM(words) AS totalWords,
                       (SELECT text FROM passage p2
                        WHERE p2.spineIndex = passage.spineIndex
                        ORDER BY p2.ordinal ASC LIMIT 1) AS firstText
                FROM passage
                WHERE \(clause)
                GROUP BY spineIndex
                ORDER BY spineIndex ASC
                """, arguments: [
                    "spine": upperBoundary.spineIndex,
                    "offset": upperBoundary.charOffset,
                ])
            var cut = maxSpine
            for row in rows {
                let sp: Int = row["spineIndex"]
                if sp >= tailScanStart,
                   let first = row["firstText"] as String?,
                   let line = first.split(whereSeparator: \.isNewline).first,
                   Self.isNonStoryTailHeading(String(line)) {
                    cut = sp - 1
                    break
                }
            }
            let eligible = rows.filter { ($0["spineIndex"] as Int) <= cut }
            return eligible.last { ($0["totalWords"] as Int? ?? 0) >= 300 }?["spineIndex"]
                ?? eligible.last?["spineIndex"]
        }
        let endBoundary = lastStorySpine.map { ReadingBoundary(spineIndex: $0, charOffset: .max) } ?? upperBoundary
        return try Self.recapPassages(
            before: endBoundary, limit: limit, excluding: hidden, bookUUID: bookUUID, in: queue,
        )
    }

    /// Which of these words the book has not used yet.
    ///
    /// The short-circuit's evidence. A reader at the end of Chapter I asking
    /// about the Cheshire Cat has met no Cheshire and no Cat by that name, and
    /// the honest answer is that the story has not revealed it — but the model,
    /// handed six excerpts that mention neither, will describe the Cat from
    /// memory anyway. So the question is answered here, in SQL, before the model
    /// is given the chance.
    ///
    /// One indexed lookup per word, and a question has three or four at most.
    ///
    /// **The passage the reader is standing in counts only up to where they
    /// stand.** It once counted whole, on the argument that a word found only
    /// in its unread tail was rare and that "met" was the conservative answer
    /// for a question. It is not conservative for an *answer*: `AskEngine`
    /// vets the model's prose through this same probe, and there "met" releases
    /// the answer — so a character introduced in the next sentence of the
    /// paragraph on screen, which retrieval had cut away from the model, was
    /// waved through when the model named them from memory. So a word whose
    /// only match before the boundary is that one passage is checked again
    /// against the part of it that has been read.
    /// - Parameter bookUUID: which book to probe. No index for it means every
    ///   word is unmet — the conservative direction, and the opposite of the
    ///   one the other retrieval methods take: unknown means unmet means refuse.
    public func unmetWords(
        _ words: [String], in bookUUID: String, before boundary: ReadingBoundary,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [String] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return words }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        return try Self.unmetWords(words, before: boundary, excluding: hidden, in: queue)
    }

    /// Series-wide spoiler guard: a word is unmet only if it has appeared in
    /// *neither* the current book before the reader's boundary *nor* any earlier
    /// volume in `scope` (with paratext/next-book previews strictly excluded).
    public func unmetWords(_ words: [String], in scope: AskScope) throws -> [String] {
        guard !words.isEmpty else { return [] }
        // Probe the current book first so the common case costs one index read.
        var remaining = try unmetWords(
            words, in: scope.current.bookUUID, before: scope.current.boundary,
            skipsParatext: scope.current.skipsParatextOverride,
        )
        for volume in scope.earlier.reversed() where !remaining.isEmpty {
            remaining = try unmetWords(
                remaining, in: volume.bookUUID, before: volume.boundary,
                skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )
        }
        return remaining
    }

    static func unmetWords(
        _ words: [String], before boundary: ReadingBoundary,
        excluding hidden: [Int] = [], in queue: DatabaseQueue,
    ) throws -> [String] {
        try queue.read { db in
            try words.filter { word in
                // `FTSQuery.all`, not `FTS5Pattern(matchingAnyTokenIn:)`, which
                // probed "jean'luc" as `jean OR luc` and called the name met
                // when only one half of it had appeared — an unmet name walking
                // straight past the spoiler guard. Quoted, it is a phrase, and
                // only the whole name counts as met.
                guard let pattern = FTSQuery.all([word]) else { return false }
                // The earliest match before the boundary, through the same
                // bounded read the search uses. In book order the passage the
                // reader is standing in comes after every whole one, so the
                // first match is a whole passage — met — whenever there is
                // one, and is the straddling passage only when nothing earlier
                // matches. No match at all, or one the cut emptied, is unmet.
                guard let first = try bounded(
                    pattern, before: boundary, order: .bookOrder, limit: 1,
                    excluding: hidden, in: db,
                ).first else { return true }
                guard first.isTruncated else { return false }
                // The match may sit in the unread tail the cut removed.
                return !Self.contains(phrase: word, in: first.passage.text)
            }
        }
    }

    /// Whether `phrase` occurs in `text` the way the FTS index would find it.
    ///
    /// The index's tokeniser, restated: `unicode61` with diacritics removed
    /// splits on everything that is not a letter or a digit and folds case, and
    /// a quoted pattern is a phrase — its tokens, adjacent and in order. So
    /// "jean'luc" is met by "Jean-Luc" and not by "Jean" alone, exactly as the
    /// SQL probe above decides it for a passage read to its end.
    static func contains(phrase: String, in text: String) -> Bool {
        let needle = ftsTokens(phrase)
        guard !needle.isEmpty else { return false }
        let haystack = ftsTokens(text)
        guard haystack.count >= needle.count else { return false }
        return (0 ... haystack.count - needle.count).contains { start in
            haystack[start ..< start + needle.count].elementsEqual(needle)
        }
    }

    static func ftsTokens(_ text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map { $0.lowercased() }
    }

    /// The people this book has introduced before the boundary, most mentioned
    /// first — the suggestion chip's whole input.
    public func topNames(
        in bookUUID: String, before boundary: ReadingBoundary, limit: Int = 5,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> [String] {
        guard let queue = try queue(
            for: bookUUID, skipsParatext: skipsParatext, extraHiddenSpines: extraHiddenSpines,
        ) else { return [] }
        let hidden = hiddenFrontMatter(
            in: bookUUID, before: boundary, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
        return try Self.topNames(before: boundary, limit: limit, excluding: hidden, in: queue)
    }

    /// Union of bounded top names across every volume in `scope`, preserving
    /// current-book names first and deduplicating by folded key.
    public func topNames(in scope: AskScope, limit: Int = AskRetriever.Limits.knownNames) throws -> [String] {
        guard scope.isSeries else {
            return try topNames(
                in: scope.current.bookUUID, before: scope.current.boundary,
                limit: limit, skipsParatext: scope.current.skipsParatextOverride,
            )
        }
        var seen: Set<String> = []
        var merged: [String] = []
        for volume in [scope.current] + scope.earlier.reversed() {
            let names = (try? topNames(
                in: volume.bookUUID, before: volume.boundary,
                limit: limit, skipsParatext: volume.skipsParatextOverride,
                extraHiddenSpines: volume.extraHiddenSpines,
            )) ?? []
            for name in names where seen.insert(NameFinder.Name.key(for: name)).inserted {
                merged.append(name)
            }
        }
        return merged
    }

    /// Union of whole-book name words across every volume in `scope` so lower-case
    /// names from earlier books (or unread parts of the current book) are all
    /// probed by the spoiler guard.
    public func nameWords(in scope: AskScope) throws -> Set<String> {
        var combined = try nameWords(in: scope.current.bookUUID)
        for volume in scope.earlier {
            combined.formUnion(try nameWords(in: volume.bookUUID))
        }
        return combined
    }

    static func topNames(
        before boundary: ReadingBoundary, limit: Int,
        excluding hidden: [Int] = [], in queue: DatabaseQueue,
    ) throws -> [String] {
        // Grouped by the folded key in SQL, then folded to one spelling in
        // Swift. The SQL alone cannot do the second half: choosing between
        // "RYN" and "Ryn" is a judgement about which the book prints more
        // often, and — on a tie — about which of them is a heading shouting.
        let rows = try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT name, nameKey, SUM(mentions) AS mentions FROM name
                WHERE \(readClause(spine: "spineIndex", offset: "firstOffset", excluding: hidden))
                GROUP BY nameKey, name
                """, arguments: [
                "spine": boundary.spineIndex, "offset": boundary.charOffset,
            ])
        }
        let names = rows.map {
            NameFinder.Name(
                name: $0["name"], spineIndex: 0, firstOffset: 0, mentions: $0["mentions"] ?? 0,
            )
        }
        return NameFinder.merge(names).prefix(limit).map(\.name)
    }

    /// Every word of every name in this book's name table — **the whole book,
    /// not bounded by the reader's position.**
    ///
    /// The one read in this file that does not go through `readClause`, and on
    /// purpose: it never chooses what the model or the reader sees. It answers
    /// "could this lower-case word in the question be somebody?", so the spoiler
    /// probe — which is bounded — can be asked about it. "who is the cheshire
    /// cat?" at the end of Chapter I has no capital to go on, and the name it
    /// asks about is by definition one the bounded table does not hold yet
    /// (R-04). What a reader can learn from it is that the question is refused,
    /// which is exactly what the capitalised spelling of the same question gets
    /// whether or not the book ever names the Cat.
    ///
    /// Folded and possessive-stripped the way `QueryTerms` folds a question, so
    /// the two compare directly. No index means no words — and `unmetWords`
    /// then calls every candidate unmet, which is the conservative direction.
    public func nameWords(in bookUUID: String) throws -> Set<String> {
        guard let queue = try queue(for: bookUUID) else { return [] }
        // Read display `name` (not folded `nameKey`) so `NLTagger(.joinNames)`
        // lowercase verbs glued onto a name ("Alice soon began", "Percy chase
        // Fred") are filtered out at read time with zero index rebuild, while
        // mixed-case name particles ("Lisan al-Gaib", "Duc d'Enghien") stay
        // intact via `contains(where: \.isUppercase)`.
        let names = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT name FROM name")
        }
        return Set(names.flatMap { display in
            display.split(whereSeparator: \.isWhitespace)
                .filter { $0.contains(where: \.isUppercase) }
                .flatMap { QueryTerms.tokens(in: String($0)).map(QueryTerms.strippingPossessive) }
        })
    }

    // MARK: - Deletion

    /// Drops one book's index. Called when its download is removed: the index
    /// is derived from a file that is no longer there, and keeping it would
    /// leave the text of a deleted book on disk.
    public func remove(bookUUID: String) {
        open[bookUUID] = nil
        clearSpanCache(for: bookUUID)
        let url = indexURL(for: bookUUID)
        for candidate in [url, Self.buildingURL(for: url)] {
            for file in Self.withCompanions(of: candidate) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Everything. Called on sign-out when the reader asks for downloads to go.
    public func removeAll() {
        open.removeAll()
        clearAllSpanCaches()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Everything except the indexes of `kept`.
    ///
    /// For sign-out on a device that also holds books the reader added from
    /// their own files: those belong to the device, not to the account leaving,
    /// and their indexes are kept with them. Every other file in the directory
    /// goes — finished indexes, half-built ones and their journals alike.
    public func removeAll(keeping kept: Set<String>) {
        guard !kept.isEmpty else { return removeAll() }
        open = open.filter { kept.contains($0.key) }
        spanVectorCache = spanVectorCache.filter { kept.contains($0.key.bookUUID) }
        spanCacheOrder.removeAll { !kept.contains($0.bookUUID) }
        var keptNames: Set<String> = []
        for uuid in kept {
            let url = indexURL(for: uuid)
            for candidate in [url, Self.buildingURL(for: url)] {
                let name = candidate.lastPathComponent
                // The companions' real names, and the `.wal` and `.shm`
                // spellings earlier builds mistook for them, which a kept
                // book's directory may still hold.
                for suffix in [""] + Self.companionSuffixes + [".wal", ".shm"] {
                    keptNames.insert(name + suffix)
                }
            }
        }
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where !keptNames.contains(entry.lastPathComponent) {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // MARK: - Opening

    /// This book's handle, opening the file if it exists and is not open yet.
    ///
    /// Caching a handle is all this does. It used to *also* record the book as
    /// the one the store was answering about, and five retrieval methods took
    /// no uuid at all and read whichever book was recorded last — so on one
    /// phone, with one question in flight: ask about *Alice*, dismiss the sheet
    /// (the job deliberately outlives it), open another book, and its sheet
    /// calls `prepare` and `isPrepared`. *Alice*'s next hop then resolved to the
    /// other book's queue while still carrying *Alice*'s spine index and
    /// character offset — the other book's unread text, cut at a page number
    /// from a different book, shown to a reader of *Alice*.
    ///
    /// The uuid is now a parameter of every query, matching `remove(bookUUID:)`
    /// and `indexURL(for:)`, which already key on it.
    ///
    /// **The cached handle is checked against the file it was opened for, every
    /// time.** Without that, a handle outlived its file. `prepare` clears the
    /// entry, then awaits `build` — which suspends once per spine item at
    /// `parsedChapter`, and an actor is reentrant at every one of those. Any
    /// isolated read landing in one of those windows (`isPrepared`, `topNames`,
    /// `retrieve`, `recapPassages`, `unmetWords`) found the *old*
    /// `<uuid>.sqlite` still on disk — `build` writes to
    /// `<uuid>.building.sqlite` — opened it, and cached it. `build` then
    /// renamed over it, unlinking the inode that handle holds, and every
    /// subsequent read for that book threw `SQLite error 10: disk I/O error`
    /// until the next `prepare`. Reproduced on the *Alice* fixture with a stale
    /// index seeded; `IndexKey.currentParserVersion = 2` arms it for every
    /// already-indexed book on first launch, because that forces a rebuild of
    /// all of them.
    ///
    /// Comparing paths would not have caught it — the path is identical either
    /// side of the rename. It is the same file *name* and a different file, so
    /// the identity is device and inode.
    private func queue(for bookUUID: String) throws -> DatabaseQueue? {
        let url = indexURL(for: bookUUID)
        guard let identity = FileIdentity.of(url) else {
            // No file, so nothing a handle could still be valid for. Dropping
            // it here is what makes `remove(bookUUID:)` safe to race with, too.
            open[bookUUID] = nil
            clearSpanCache(for: bookUUID)
            return nil
        }
        if let cached = open[bookUUID], cached.identity == identity { return cached.queue }
        clearSpanCache(for: bookUUID)
        let queue = try Self.openQueue(at: url)
        let frontMatter = try? Self.storedFrontMatterSpines(in: queue)
        open[bookUUID] = OpenIndex(queue: queue, identity: identity, frontMatterSpines: frontMatter)
        return queue
    }

    /// Fail-closed wrapper for queries that force paratext filtering on
    /// (`skipsParatext == true`, i.e. earlier series volumes): refuses to read
    /// an index whose paratext classification is missing/stale OR whose
    /// per-scope defense-in-depth guard set (`extraHiddenSpines`) was not computed.
    private func queue(
        for bookUUID: String,
        skipsParatext: Bool?,
        extraHiddenSpines: Set<Int>? = nil,
    ) throws -> DatabaseQueue? {
        guard let queue = try queue(for: bookUUID) else { return nil }
        if skipsParatext == true,
           open[bookUUID]?.frontMatterSpines == nil || extraHiddenSpines == nil {
            return nil
        }
        return queue
    }

    // MARK: - Paratext skip list

    /// Whether `bookUUID` has a verified current-version paratext classification
    /// loaded (validating on-disk file identity via `queue(for:)`).
    public func isParatextClassified(in bookUUID: String) -> Bool {
        guard (try? queue(for: bookUUID)) != nil else { return false }
        return open[bookUUID]?.frontMatterSpines != nil
    }

    /// Computes value-captured defense-in-depth hidden spines for every earlier
    /// volume in `scope` and returns a guarded `AskScope` (dropping any earlier
    /// volume whose index cannot be opened, is unclassified, or looks like an
    /// omnibus containing the current book).
    ///
    /// 1. Inert front pages before `storyStart` (cover/title/copyright).
    /// 2. Tail cut from the first detected back-matter spine through end of file
    ///    (clamped to `spineCount`, catching multi-chapter previews where
    ///    `sweepPreviewRun` aborted or unlabelled previews after back matter).
    /// 3. Mechanical Book-N overlap guard: collects normalised paragraph & line
    ///    fingerprints from the current book's opening story chapters and hides
    ///    any trailing spine (from byte-weight `backScanStart` onward) that
    ///    matches — plus drops an omnibus volume if >= 2 earlier spines match.
    public func guardingEarlierVolumes(in scope: AskScope) throws -> AskScope {
        guard scope.isSeries else { return scope }
        guard let currentQueue = try queue(for: scope.current.bookUUID) else {
            throw AskFailure.indexFailed
        }
        let currentPackage = scope.current.source.package
        let currentSpineCount = currentPackage.spine.count
        let currentStoryStart = min(
            BookIdentityScrubber.storyStart(package: currentPackage),
            currentSpineCount,
        )
        let currentFront = open[scope.current.bookUUID]?.frontMatterSpines?.front ?? []
        let substantialOpeningSpines: [Int] = try currentQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT spineIndex FROM passage
                WHERE spineIndex >= :start
                GROUP BY spineIndex
                HAVING SUM(words) >= 300
                ORDER BY spineIndex ASC
                """, arguments: ["start": currentStoryStart])
            return rows.compactMap { row -> Int? in
                let sp: Int = row["spineIndex"]
                return currentFront.contains(sp) ? nil : sp
            }.prefix(4).map { $0 }
        }
        let openingSpines: [Int] = if !substantialOpeningSpines.isEmpty {
            substantialOpeningSpines
        } else {
            Array(currentStoryStart ..< min(currentSpineCount, currentStoryStart + 4))
        }
        var currentFingerprints: Set<String> = []
        if !openingSpines.isEmpty {
            let paragraphs = try Self.openingParagraphsBySpine(openingSpines, in: currentQueue)
            for list in paragraphs.values {
                for text in list {
                    Self.insertOverlapFingerprints(of: text, into: &currentFingerprints)
                }
            }
        }

        var guardedEarlier: [AskScope.Volume] = []
        var missing = scope.missingNumbers

        for volume in scope.earlier {
            guard let volQueue = try queue(for: volume.bookUUID),
                  let classification = open[volume.bookUUID]?.frontMatterSpines
            else {
                if let n = volume.bookNumber { missing.append(n) }
                continue
            }
            let spineCount = volume.source.package.spine.count
            var extra: Set<Int> = []

            // 1. Inert title/copyright pages before storyStart.
            let storyStart = min(volume.earlierStoryStart, spineCount)
            if storyStart > 0 {
                for s in 0 ..< storyStart { extra.insert(s) }
            }

            // 2. Tail cut from first detected back-matter spine (clamped).
            if let firstBack = classification.back.min() {
                let start = min(max(firstBack, 0), spineCount)
                if start < spineCount {
                    for s in start ..< spineCount { extra.insert(s) }
                }
            }

            // 3. Mechanical overlap guard against current book's opening story spines.
            var isOmnibusContainingCurrent = false
            if !currentFingerprints.isEmpty, spineCount >= 2 {
                let allSpines = Array(0 ..< spineCount)
                let paragraphs: [Int: [String]]
                do {
                    paragraphs = try Self.openingParagraphsBySpine(allSpines, in: volQueue)
                } catch {
                    if let n = volume.bookNumber { missing.append(n) }
                    continue
                }
                let scanStart = min(
                    FrontMatterClassifier.backScanStart(weights: volume.source.package.spineWeights),
                    spineCount,
                )
                var preMidMatches = 0
                var trailingMatches = 0
                var firstTrailingMatch: Int?
                for spine in allSpines {
                    guard let list = paragraphs[spine],
                          Self.matchesOverlapFingerprints(list, against: currentFingerprints)
                    else { continue }
                    if spine < scanStart {
                        preMidMatches += 1
                    } else {
                        trailingMatches += 1
                        if firstTrailingMatch == nil {
                            firstTrailingMatch = spine
                        }
                    }
                }
                let weights = volume.source.package.spineWeights
                let totalWeight = weights.reduce(0, +)
                let tailWeightRatio: Double = if let firstOverlap = firstTrailingMatch,
                                                 totalWeight > 0, firstOverlap < weights.count {
                    weights[firstOverlap...].reduce(0, +) / totalWeight
                } else {
                    0
                }
                let tailSpines = firstTrailingMatch.map { spineCount - $0 } ?? 0
                if preMidMatches >= 2 || (trailingMatches >= 2 && tailSpines >= 20 && tailWeightRatio > 0.12) {
                    isOmnibusContainingCurrent = true
                } else if let firstOverlap = firstTrailingMatch {
                    for s in firstOverlap ..< spineCount { extra.insert(s) }
                }
            }

            if isOmnibusContainingCurrent {
                if let n = volume.bookNumber { missing.append(n) }
                continue
            }
            guardedEarlier.append(volume.withExtraHiddenSpines(extra))
        }

        return AskScope(current: scope.current, earlier: guardedEarlier, missingNumbers: missing)
    }

    /// Inserts normalised 120-character fingerprints for both the whole passage
    /// and each `\n`-separated line so prepended preview banners/headings never
    /// shift the fingerprint away from the current book's prose.
    static func insertOverlapFingerprints(of text: String, into set: inout Set<String>) {
        if let fp = overlapFingerprint(text) { set.insert(fp) }
        if text.contains("\n") {
            for line in text.split(separator: "\n") {
                if let fp = overlapFingerprint(String(line)) { set.insert(fp) }
            }
        }
    }

    private static func matchesOverlapFingerprints(
        _ paragraphs: [String],
        against target: Set<String>,
    ) -> Bool {
        for text in paragraphs {
            if let fp = overlapFingerprint(text), target.contains(fp) { return true }
            if text.contains("\n") {
                for line in text.split(separator: "\n") {
                    if let fp = overlapFingerprint(String(line)), target.contains(fp) { return true }
                }
            }
        }
        return false
    }

    /// Normalised 120-character paragraph fingerprint for overlap detection.
    /// Requires at least 80 alphanumeric characters so short headings or epigraphs
    /// never false-match across books.
    static func overlapFingerprint(_ text: String) -> String? {
        let folded = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
        guard folded.count >= 80 else { return nil }
        return String(folded.prefix(120))
    }

    /// Paratext spine indices hidden for queries at `boundary`: front-matter
    /// spines strictly behind `boundary.spineIndex` plus all back-matter spines.
    private func hiddenFrontMatter(
        in bookUUID: String,
        before boundary: ReadingBoundary,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) -> [Int] {
        hiddenFrontMatter(
            in: bookUUID, beforeSpine: boundary.spineIndex, skipsParatext: skipsParatext,
            extraHiddenSpines: extraHiddenSpines,
        )
    }

    private func hiddenFrontMatter(
        in bookUUID: String,
        beforeSpine spineIndex: Int,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) -> [Int] {
        let enabled = skipsParatext ?? paratextFilteringEnabled.withLock { $0 }
        guard enabled else { return [] }
        var hidden: Set<Int> = []
        if let classification = open[bookUUID]?.frontMatterSpines, !classification.isEmpty {
            hidden.formUnion(classification.hidden(atSpine: spineIndex))
        }
        // Defense-in-depth tail/overlap/front guards apply strictly on forced
        // earlier-volume reads (`skipsParatext == true`), leaving single-book
        // PR #21 behaviour untouched.
        if skipsParatext == true, let extra = extraHiddenSpines {
            hidden.formUnion(extra)
        }
        return hidden.sorted()
    }

    private func allHiddenParatext(
        in bookUUID: String,
        skipsParatext: Bool? = nil,
        extraHiddenSpines: Set<Int>? = nil,
    ) -> [Int] {
        let enabled = skipsParatext ?? paratextFilteringEnabled.withLock { $0 }
        guard enabled else { return [] }
        var hidden: Set<Int> = []
        if let classification = open[bookUUID]?.frontMatterSpines, !classification.isEmpty {
            hidden.formUnion(classification.all)
        }
        if skipsParatext == true, let extra = extraHiddenSpines {
            hidden.formUnion(extra)
        }
        return hidden.sorted()
    }

    /// Lazily ensures `meta['frontMatterSpines']` matches the current classifier
    /// version without rebuilding the index or touching `embed_span`.
    private func ensureFrontMatterSpines(for source: BookSource, in queue: DatabaseQueue) throws {
        if let raw = try Self.rawFrontMatterSpines(in: queue),
           let decoded = FrontMatterClassifier.decode(raw) {
            open[source.bookUUID]?.frontMatterSpines = decoded
            return
        }
        let classification = try Self.classifyAndStoreFrontMatter(package: source.package, in: queue)
        open[source.bookUUID]?.frontMatterSpines = classification
    }

    static func classifyAndStoreFrontMatter(
        package: EPUBPackage, in queue: DatabaseQueue,
    ) throws -> FrontMatterClassifier.Classification {
        let candidates = FrontMatterClassifier.candidateSpinesNeedingText(package: package)
        let openingText = try openingTextBySpine(candidates, in: queue)
        let classification = FrontMatterClassifier.classify(package: package, openingText: openingText)
        let encoded = FrontMatterClassifier.encode(classification)
        try queue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta(key, value) VALUES ('frontMatterSpines', ?)",
                arguments: [encoded],
            )
        }
        return classification
    }

    static func rawFrontMatterSpines(in queue: DatabaseQueue) throws -> String? {
        try queue.read { db in
            try String.fetchOne(
                db, sql: "SELECT value FROM meta WHERE key = 'frontMatterSpines'",
            )
        }
    }

    static func storedFrontMatterSpines(in queue: DatabaseQueue) throws -> FrontMatterClassifier.Classification? {
        guard let raw = try rawFrontMatterSpines(in: queue),
              let decoded = FrontMatterClassifier.decode(raw)
        else { return nil }
        return decoded
    }

    /// Reads the first four passages per candidate spine straight from SQLite
    /// (zero ZIP inflation).
    static func openingParagraphsBySpine(_ spines: [Int], in queue: DatabaseQueue) throws -> [Int: [String]] {
        guard !spines.isEmpty else { return [:] }
        let list = spines.sorted().map(String.init).joined(separator: ",")
        let rows = try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT spineIndex, text
                FROM passage
                WHERE spineIndex IN (\(list)) AND ordinal < 4
                ORDER BY spineIndex, ordinal
                """)
        }
        var grouped: [Int: [String]] = [:]
        for row in rows {
            let spineIndex: Int = row["spineIndex"]
            let text: String = row["text"]
            grouped[spineIndex, default: []].append(text)
        }
        return grouped
    }

    /// Reads up to `FrontMatterClassifier.openingTextLimit` characters of early
    /// passage text per candidate spine straight from SQLite (zero ZIP inflation).
    static func openingTextBySpine(_ spines: [Int], in queue: DatabaseQueue) throws -> [Int: String] {
        let grouped = try openingParagraphsBySpine(spines, in: queue)
        var result: [Int: String] = [:]
        result.reserveCapacity(grouped.count)
        for (spineIndex, parts) in grouped {
            result[spineIndex] = String(
                parts.joined(separator: "\n").prefix(FrontMatterClassifier.openingTextLimit),
            )
        }
        return result
    }

    static func openQueue(at url: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        // A build writes while the reader's previous question is still reading.
        configuration.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: configuration)
    }

    /// Synchronous for the same reason `insert(_:into:)` is.
    static func storedKey(in queue: DatabaseQueue) throws -> IndexKey? {
        try queue.read { db in try storedKey(db) }
    }

    static func storedKey(_ db: Database) throws -> IndexKey? {
        guard let raw = try String.fetchOne(
            db, sql: "SELECT value FROM meta WHERE key = 'indexKey'",
        ) else { return nil }
        return IndexKey(storedValue: raw)
    }

    static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    // MARK: - Schema

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
            try db.create(table: "chapter") { t in
                t.primaryKey("spineIndex", .integer)
                t.column("href", .text).notNull()
                /// UTF-16 length of the rendered chapter, so a boundary can be
                /// clamped without re-parsing.
                t.column("length", .integer).notNull()
            }
            try db.create(table: "passage") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("spineIndex", .integer).notNull()
                t.column("ordinal", .integer).notNull()
                t.column("start", .integer).notNull()
                t.column("end", .integer).notNull()
                t.column("words", .integer).notNull()
                t.column("text", .text).notNull()
            }
            // Book order is every query's ORDER BY and the boundary's WHERE.
            try db.create(
                index: "passage_on_position", on: "passage", columns: ["spineIndex", "start"],
            )
            // External-content FTS, synchronised with `passage`: one copy of
            // the text, and the triggers keep the index honest. Diacritics
            // removed to match `QueryTerms.tokens`, which folds them — a
            // question about "Bronte" has to reach a book that writes "Brontë".
            try db.create(virtualTable: "passage_fts", using: FTS5()) { t in
                t.synchronize(withTable: "passage")
                t.tokenizer = .unicode61(diacritics: .remove)
                t.column("text")
            }
            try db.create(table: "name") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("spineIndex", .integer).notNull()
                t.column("firstOffset", .integer).notNull()
                t.column("mentions", .integer).notNull()
            }
            try db.create(index: "name_on_position", on: "name", columns: ["spineIndex", "firstOffset"])
        }
        // One spelling per person. Without this a book that shouts "RYN" in a
        // chapter heading and prints "Ryn" in the prose keeps two rows, splits
        // the mention count between them, and drops its own protagonist out of
        // the top of the name table — which is the list that promotes a token
        // `NLTagger` missed. `IndexKey.currentSchemaVersion` is bumped with it,
        // so every index built before this rebuilds on the next `prepare`.
        migrator.registerMigration("v2") { db in
            try db.alter(table: "name") { t in
                t.add(column: "nameKey", .text).notNull().defaults(to: "")
            }
            try db.create(index: "name_on_key", on: "name", columns: ["nameKey"])
        }
        return migrator
    }
}

// MARK: -

/// How a bounded search hands back what it found.
public enum PassageOrder: Sendable, Hashable {
    /// SQLite's bm25, best first. What a general question wants.
    case relevance
    /// Reading order, earliest first.
    ///
    /// The order the evidence scan uses, and the reason its `LIMIT 300` is not
    /// a lottery: a novel introduces a character in the first paragraphs that
    /// mention them, so keeping the *earliest* hits keeps the sentences that
    /// say who somebody is. Relevance order under the same cap keeps whichever
    /// three hundred paragraphs repeat the name most, which is the opposite.
    case bookOrder
    /// Reverse reading order, newest read hit first.
    case newestFirst

    var clause: String {
        switch self {
        case .relevance: "bm25(passage_fts)"
        case .bookOrder: "passage.spineIndex, passage.start"
        case .newestFirst: "passage.spineIndex DESC, passage.ordinal DESC"
        }
    }

    /// What goes in the SELECT for the score.
    ///
    /// Zero for a book-ordered scan, because `bm25()` is not free: it is
    /// computed per returned row, and three hundred of them was two thirds of
    /// the whole evidence scan's time on a 300,000-word book. Nothing
    /// downstream of the evidence path reads the score — the sentences decide.
    var score: String {
        switch self {
        case .relevance: "bm25(passage_fts)"
        case .bookOrder, .newestFirst: "0.0"
        }
    }
}

// MARK: -

/// A passage that came back from a search, with what the search thought of it.
public struct RetrievedPassage: Sendable, Hashable {
    public var passage: Passage
    /// SQLite's bm25, which is *negative* and better the lower it is. The
    /// ranker negates it; nothing else should.
    public var bm25: Double
    /// Whether this is the passage the reader is standing in, cut short.
    public var isTruncated: Bool

    public init(passage: Passage, bm25: Double, isTruncated: Bool) {
        self.passage = passage
        self.bm25 = bm25
        self.isTruncated = isTruncated
    }
}
