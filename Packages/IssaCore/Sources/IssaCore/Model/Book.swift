import Foundation

/// A book as returned by `GET /api/v2/books` and `GET /api/v2/books/{uuid}`.
///
/// Modelled against live JSON from `web-v2.14.21` and `web-v3.0.0-beta.40`
/// servers. 3.x only adds to the shape — a cover reference on each format, a
/// `label` on each status, and a status that may be `null` — so one type decodes
/// both, and the additions are optional. Two things about the list endpoint
/// shape the whole client:
///
/// 1. It takes no query parameters and returns the entire library in one
///    unpaginated array. We ingest it wholesale and derive search, facets and
///    shelves locally, which is both faster and works offline.
/// 2. It embeds this user's `position` and `status`, so a single request yields
///    the catalogue *and* all reading progress. There is no separate progress
///    fetch on first sync.
public struct Book: Codable, Hashable, Sendable, Identifiable {
    /// Stable identity. `id` below is a legacy integer kept for older clients;
    /// always key on `uuid`.
    public var uuid: String
    /// Legacy auto-increment id, kept by the server for pre-uuid clients.
    /// Never key on it.
    public var legacyID: Int?

    public var title: String
    public var subtitle: String?
    public var description: String?
    public var language: String?
    public var publicationDate: FlexibleDate?

    /// Server-wide rating, distinct from this user's rating (`GET /books/{id}/rating`).
    public var rating: Double?
    /// Total audio duration in seconds, when the book has audio.
    public var duration: Double?
    public var pageCount: Int?
    public var assetDir: String?

    public var alignedAt: FlexibleDate?
    public var alignedWith: String?
    public var alignedByStorytellerVersion: String?

    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    // Creators are split by role server-side: `aut` and `nrt` get their own
    // arrays, and everything else (translator, editor, illustrator…) lands in
    // `creators` carrying an explicit `role`.
    public var authors: [Creator]
    public var narrators: [Creator]
    public var creators: [Creator]

    public var series: [SeriesMembership]
    public var tags: [Tag]
    public var collections: [Collection]
    public var identifiers: [Identifier]
    /// Ratings gathered from external sources, keyed to those identifiers.
    /// Absent on servers with no external source configured.
    public var externalData: [ExternalData]?

    /// Per-user reading status ("To read" / "Reading" / "Read"). Present only
    /// when the request is authenticated.
    ///
    /// The server also changes this on its own when a reading position is
    /// written, so a locally-set value can be superseded by simply reading on.
    /// On 3.x it can also be `null` — a reader may clear it, deleting a custom
    /// status clears it from every book that had it, and a library with no
    /// default status never sets one — and 3.x never advances a book out of
    /// that state: its position write updates a status row, and a book with no
    /// status has no row to update. `StatusAdvance` is the client doing what
    /// the server meant to; `LibraryArrangement.stage(of:)` shelves such a book
    /// where that rule would file it in the meantime — unstarted with no
    /// position, "Reading" with any position short of 98%, "Read" at 98% or
    /// past it.
    public var status: Status?
    /// Per-user reading position. Present only when authenticated, and `nil`
    /// until the book has been opened at least once.
    public var position: StoredPosition?

    public var ebook: EbookFormat?
    public var audiobook: AudiobookFormat?
    public var readaloud: ReadaloudFormat?

    /// Set only on a book the reader added from their own files, and never by
    /// a server: `LibraryService` strips it from everything it decodes, so a
    /// catalogue cannot make one of its books look like a file on this device.
    /// See `LocalCopy` and `Book.local(uuid:metadata:narrationDuration:copy:)`.
    public var localCopy: LocalCopy?

    public var id: String { uuid }

    private enum CodingKeys: String, CodingKey {
        case uuid
        case legacyID = "id"
        case title, subtitle, description, language, publicationDate
        case rating, duration, pageCount, assetDir
        case alignedAt, alignedWith, alignedByStorytellerVersion
        case createdAt, updatedAt
        case authors, narrators, creators
        case series, tags, collections, identifiers, externalData
        case status, position
        case ebook, audiobook, readaloud
        // A name no Storyteller version sends, so a server's own field can
        // never land here by coincidence; one sent on purpose is stripped.
        case localCopy = "issaLocal"
    }
}

public extension Book {
    /// The formats this book is actually available in.
    /// Every format the server has a row for, whether or not it can serve it.
    /// For anything user-facing prefer `servableFormats`.
    var availableFormats: Set<BookFormat> {
        var formats: Set<BookFormat> = []
        if ebook != nil { formats.insert(.ebook) }
        if audiobook != nil { formats.insert(.audiobook) }
        if readaloud != nil { formats.insert(.readaloud) }
        return formats
    }

    /// True when the book has audio synchronised to its text.
    var hasReadalong: Bool { readaloud?.filepath != nil }

    /// The formats the server can actually serve, as opposed to the rows it
    /// happens to have created.
    ///
    /// Distinct from `availableFormats`, which is a bare `!= nil` check: the
    /// server creates a readaloud row when alignment is merely *requested*, so
    /// a book can carry one with no file behind it. A badge promising narration
    /// the server cannot serve is a lie the reader only discovers after tapping.
    var servableFormats: Set<BookFormat> {
        var formats: Set<BookFormat> = []
        if ebook != nil, ebook?.missing != true { formats.insert(.ebook) }
        if audiobook?.filepath != nil, audiobook?.missing != true { formats.insert(.audiobook) }
        if readaloud?.filepath != nil, readaloud?.missing != true { formats.insert(.readaloud) }
        return formats
    }

    /// Whether the server can serve narration for this book: a read-along or
    /// an audiobook with a file behind it that the server has not lost.
    ///
    /// What "With audio" means — the shelf, the count on its chip and the
    /// Browse rail. They read the rows instead (`hasReadalong` or any
    /// audiobook row), while the cover's mark, the Listen button and CarPlay
    /// read `servableFormats`, so a book whose audio row had no file sat on
    /// the shelf with nothing on its screen to play.
    var hasServableAudio: Bool {
        let formats = servableFormats
        return formats.contains(.readaloud) || formats.contains(.audiobook)
    }

    /// Whether opening this book leads to the reader at all. An audiobook-only
    /// book has no on-screen text, so a "resume reading" request for it lands on
    /// the detail screen instead — callers use this to keep that promise honest.
    var isReadable: Bool {
        servableFormats.contains(.ebook) || servableFormats.contains(.readaloud)
    }

    /// Book-level completion, 0...1, from the stored Readium locator.
    var progress: Double? { position?.locator.totalProgression }

    /// Adopts a position the app has just written itself.
    ///
    /// Refuses one older than the position already held. The server applies
    /// exactly this rule to a write, and without it here a save completing out
    /// of order — the mutation queue draining an earlier page after a later one
    /// — makes the Continue card walk backwards.
    mutating func adopt(position locator: ReadiumLocator, timestamp: Double) {
        if let position, position.timestamp > timestamp { return }
        position = StoredPosition(
            uuid: position?.uuid, locator: locator, timestamp: timestamp)
    }

    /// Takes everything the server says about this book except a reading
    /// position older than the one already held — and, when asked, the status.
    ///
    /// The catalogue is refetched wholesale, and a refetch that predates a write
    /// still sitting in the mutation queue carries a stale `position`. Assigning
    /// it verbatim walks the Continue card — and the place the reader resumes at
    /// — backwards by however long the queue has been holding.
    ///
    /// Title, formats, alignment, tags and page counts are all newer server
    /// truth and are taken as given. The position is kept by its timestamp,
    /// which the book carries. The status carries nothing to compare, so the
    /// caller says whether this copy's is one the server may not hold yet.
    ///
    /// - Parameter keepingStatus: keep this copy's `status` over the server's.
    ///   A stale status is not cosmetic when this device set it: a refresh
    ///   that puts the server's older value back shows the reader a choice
    ///   undone, and on 3.x an empty one invites the next position write to
    ///   file the book again over what the reader chose. Whether the write is
    ///   still unsent is the app's to know — the queue and the writes on their
    ///   way into it — so this only applies the answer, the same way at every
    ///   merge. It is applied before the position rule returns early, because
    ///   a book with no position of its own can still have a status set on it.
    func reconciled(with fresh: Book, keepingStatus: Bool = false) -> Book {
        var merged = fresh
        if keepingStatus { merged.status = status }
        guard let mine = position else { return merged }
        // A server that has never heard of our position must not clear it: the
        // write may simply not have drained yet.
        if fresh.position.map({ mine.timestamp > $0.timestamp }) ?? true {
            merged.position = mine
        }
        return merged
    }

    /// Display byline. Falls back to narrators only if there is no author at all.
    var byline: String {
        let names = authors.isEmpty ? narrators.map(\.name) : authors.map(\.name)
        return names.joined(separator: ", ")
    }

    /// The series to name where there is only room for one.
    ///
    /// A book can belong to two — an omnibus sits in its own series and in the
    /// publisher's — and a cover badge or a one-line caption has to pick one.
    /// The first membership carrying a position wins, because it is the only
    /// one that can say *which* book this is; an unnumbered membership is a
    /// shelf label, and naming it in place of "Book 2" loses the number the
    /// reader was after. Screens with room for every membership — the book
    /// screen's hero — read `series` directly instead.
    var primarySeries: SeriesMembership? {
        series.first { $0.position != nil } ?? series.first
    }

    /// The subtitle worth putting on a screen, or nil when there is none.
    ///
    /// The server has always sent this and the app has always kept it —
    /// `LibraryStore` flattens it into the search index, which is why typing
    /// "afternoon" finds *Alice's Adventures in Wonderland* — but no screen has
    /// ever drawn it. In the captured `web-v2.14.21` response one of the five
    /// books carries one ("A Tale for a Summer Afternoon") and the other four
    /// send `null`, so both cases are ordinary.
    ///
    /// Trimmed to nil here rather than checked with `!isEmpty` at the call
    /// site, because the two differ on the case that shows: a subtitle of
    /// `"   "` passes `!isEmpty`, and `Text("   ")` draws an invisible line
    /// that still takes a row of height and its stack's 8pt gap with it — a
    /// hole under the title with nothing in it. Metadata lifted out of an EPUB
    /// carries whatever whitespace the packager left around it.
    ///
    /// Deliberately not compared against `title`. A catalogue that repeats the
    /// title as the subtitle would show it twice, but this server does not, and
    /// a rule with no bug behind it is a rule nobody can check.
    var displaySubtitle: String? {
        guard let subtitle else { return nil }
        let trimmed = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public enum BookFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case ebook
    case audiobook
    case readaloud
}

public struct Creator: Codable, Hashable, Sendable, Identifiable {
    public var uuid: String
    /// Legacy auto-increment id; never key on it.
    public var legacyID: Int?
    public var name: String
    /// Sort form, e.g. "Carroll, Lewis".
    public var fileAs: String?
    /// MARC relator code, present only in the mixed `creators` array.
    /// `aut` and `nrt` are pre-split into their own arrays.
    public var role: String?
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    public var id: String { uuid }

    private enum CodingKeys: String, CodingKey {
        case uuid
        case legacyID = "id"
        case name, fileAs, role, createdAt, updatedAt
    }
}

public struct SeriesMembership: Codable, Hashable, Sendable, Identifiable {
    public var uuid: String
    public var name: String
    public var featured: Bool?
    /// Position within the series; fractional values are legal (e.g. 1.5 for a novella).
    public var position: Double?
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    public var id: String { uuid }

    public init(
        uuid: String,
        name: String,
        featured: Bool? = nil,
        position: Double? = nil,
        createdAt: FlexibleDate? = nil,
        updatedAt: FlexibleDate? = nil,
    ) {
        self.uuid = uuid
        self.name = name
        self.featured = featured
        self.position = position
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uuid = try container.decode(String.self, forKey: .uuid)
        name = try container.decode(String.self, forKey: .name)
        featured = try container.decodeIfPresent(Bool.self, forKey: .featured)
        // Storyteller 2.x sends numeric positions while 3.x may serialise them
        // as strings ("1", "1.5"); accept both without dropping the book row.
        if let value = try? container.decodeIfPresent(Double.self, forKey: .position) {
            position = value.isFinite ? value : nil
        } else if let text = try? container.decodeIfPresent(String.self, forKey: .position),
                  let parsed = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  parsed.isFinite {
            position = parsed
        } else {
            position = nil
        }
        createdAt = try container.decodeIfPresent(FlexibleDate.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(FlexibleDate.self, forKey: .updatedAt)
    }
}

public struct Tag: Codable, Hashable, Sendable, Identifiable {
    public var uuid: String
    public var name: String
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    public var id: String { uuid }
}

public struct Collection: Codable, Hashable, Sendable, Identifiable {
    public var uuid: String
    public var name: String
    public var description: String?
    public var isPublic: Bool?
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    public var id: String { uuid }

    private enum CodingKeys: String, CodingKey {
        case uuid, name, description
        case isPublic = "public"
        case createdAt, updatedAt
    }
}

public struct Status: Codable, Hashable, Sendable, Identifiable {
    public var uuid: String
    /// What the status *is*. 2.14.21 ships exactly the three built-ins, with no
    /// API to add or rename one, so there this is also what it says. 3.x keeps
    /// the built-in names fixed — the server keys its own rules on them — lets
    /// an admin add statuses named as they like, and puts any rewording in
    /// `label`, which makes this the steadier of the two to classify by.
    public var name: String
    /// What the status *says*, on 3.x: "Read" relabelled "Finished" still has
    /// the name "Read". nil on 2.x, which has no such field.
    public var label: String?
    public var isDefault: Bool?
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    public var id: String { uuid }

    /// What to show a reader: the label where the server has one, as its own
    /// web UI does, and the name everywhere else.
    ///
    /// A blank label counts as none. 3.x's admin dialog accepts a label of
    /// spaces and its API accepts `""`, and `label ?? name` passed either one
    /// straight through: a status pill with nothing in it, a menu entry with
    /// no words, and an accessibility value VoiceOver reads as silence. The
    /// name is always there to fall back on, as `Identifier.label` falls back
    /// to its slug. A label with words in it is shown as the server sent it.
    public var displayName: String {
        guard let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return name
        }
        return label
    }

    /// The three statuses a default install ships with. Compared by name because
    /// the uuids are generated per-server and an admin may add their own.
    public static let toReadName = "To read"
    public static let readingName = "Reading"
    public static let readName = "Read"
}

public struct Identifier: Codable, Hashable, Sendable, Identifiable {
    /// The identifier *type's* uuid: the server serialises the type joined with
    /// the value, so this is not unique per book.
    public var uuid: String?
    /// Slug, e.g. `isbn-13`, `audible`, `hardcover-book-slug`.
    public var kind: String?
    /// Display name, e.g. "ISBN-13", "Audible ASIN".
    public var name: String?
    /// A URL with `{value}` to substitute, when the type has one configured.
    public var urlTemplate: String?
    public var externalSourceUuid: String?
    public var value: String?

    public var id: String { (uuid ?? "") + (value ?? "") }

    /// Where to look this identifier up, when the server knows.
    public var url: URL? {
        guard let urlTemplate, let value else { return nil }
        let filled = urlTemplate.replacingOccurrences(of: "{value}", with: value)
        return URL(string: filled)
    }

    /// What to call this to a reader. Falls back to the slug, then to nothing:
    /// a value with no label at all is worse than a slightly ugly one.
    public var label: String {
        if let name, !name.isEmpty { return name }
        if let kind, !kind.isEmpty { return kind.uppercased() }
        return "Identifier"
    }
}

/// A rating carried in from somewhere else — Hardcover, at the time of writing.
///
/// The scale travels with the rating because sources do not agree on one: the
/// server records min and max per source precisely so a client does not have to
/// assume five stars.
public struct ExternalData: Codable, Hashable, Sendable, Identifiable {
    public var uuid: String
    public var rating: Double
    public var fetchedAt: FlexibleDate?
    public var sourceUuid: String?
    public var sourceName: String?
    public var sourceColor: String?
    public var sourceUrl: String?
    public var sourceRatingIcon: String?
    public var sourceRatingMin: Double?
    public var sourceRatingMax: Double?

    public var id: String { uuid }

    /// The rating as a fraction of its own scale, for drawing it on ours.
    public var normalized: Double? {
        let low = sourceRatingMin ?? 0
        guard let high = sourceRatingMax, high > low else { return nil }
        return ((rating - low) / (high - low)).asProgression ?? 0
    }

    /// "4.3 of 5" — stated in the source's own terms rather than converted,
    /// because a reader who knows Hardcover expects Hardcover's numbers.
    public var ratingText: String {
        let value = rating.formatted(.number.precision(.fractionLength(0 ... 1)))
        guard let high = sourceRatingMax else { return value }
        return "\(value) of \(high.formatted(.number.precision(.fractionLength(0))))"
    }
}

/// A stored reading position, as embedded in a book payload.
public struct StoredPosition: Codable, Hashable, Sendable {
    public var uuid: String?
    public var locator: ReadiumLocator
    /// Epoch milliseconds. The server rejects a write whose timestamp is older
    /// than the stored one — and also one that is *equal* with a different
    /// locator — so millisecond resolution matters.
    public var timestamp: Double
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?

    /// When this position was written, as an instant rather than a number.
    ///
    /// The trap this exists to close: `timestamp` above is epoch
    /// **milliseconds**, and `AudioAnchor.writtenAt` is epoch **seconds**. Both
    /// are `Double`, both are named for the same idea, and comparing them
    /// directly with `>` is always false for any two writes this decade — so a
    /// rule about which of the two is newer would read as wired up while doing
    /// nothing at all. `Date` is the one type both can be converted into
    /// without either side having to remember which unit the other chose.
    public var writtenAt: Date { Date(timeIntervalSince1970: timestamp / 1000) }

    /// Spelled out because the app builds one itself: a position the app has
    /// just written is already known locally, and asking the server to read it
    /// back is both a round trip and a chance to read a staler value.
    public init(
        uuid: String? = nil,
        locator: ReadiumLocator,
        timestamp: Double,
        createdAt: FlexibleDate? = nil,
        updatedAt: FlexibleDate? = nil,
    ) {
        self.uuid = uuid
        self.locator = locator
        self.timestamp = timestamp
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Formats

/// A 3.x cover: the content hash `/api/v2/images/{sha256}` serves it under.
///
/// Each format carries its own, because each format has its own art — the
/// audiobook's is square. The server sends `width`, `height`, `blurhash` and
/// `colors` beside the hash; decoding ignores them, since drawing a placeholder
/// from them would be new functionality rather than parity.
public struct CoverReference: Codable, Hashable, Sendable {
    public var sha256: String

    // Spelled out rather than synthesised, because the decoder below names them.
    enum CodingKeys: String, CodingKey {
        case sha256
    }

    /// Whether this is 64 lowercase hex characters, which is all the server
    /// ever writes.
    ///
    /// The value is interpolated into a URL path and, by the app, a cache file
    /// name — the same exposure that makes the catalogue refuse a uuid that is
    /// not a uuid (`LibraryService.refusingUnsafeIdentifiers`). A reference
    /// that fails this is treated as absent, not repaired.
    public var isUsable: Bool {
        sha256.utf8.count == 64 && sha256.utf8.allSatisfy { byte in
            (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                || (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
        }
    }
}

// In an extension so the memberwise initialiser survives beside it.
extension CoverReference {
    /// Decoded leniently: a `cover` that is not an object with a string
    /// `sha256` becomes an unusable reference, which every reader of this type
    /// already treats as no cover at all.
    ///
    /// Throwing would not stay local. It would fail the format, and the format
    /// would fail its `Book` — so a reshaped cover on most books would stop
    /// the catalogue refreshing (`LibraryService.checked`), where 1.2.0 ignored
    /// the key and read on, and on one book would leave it behind its copy
    /// here. beta.40 always sends a string hash, but this client follows a beta
    /// line, and an unreadable cover already has an answer: the placeholder.
    /// That is the opposite trade from `FlexibleDate`, which throws because a
    /// wrong date is silent; a missing cover is visible and costs one image.
    public init(from decoder: any Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        // `try?` flattens the doubly-optional decodeIfPresent result.
        sha256 = (try? container?.decodeIfPresent(String.self, forKey: .sha256)) ?? ""
    }
}

public struct EbookFormat: Codable, Hashable, Sendable {
    public var uuid: String
    public var filepath: String?
    public var missing: Bool?
    public var isEpub2: Bool?
    public var fingerprint: String?
    public var pageCount: Int?
    public var fileSize: Int?
    public var identifiers: [Identifier]
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?
    /// 3.x only, and `null` when the format has no image. See `Book.coverReference(for:)`.
    public var cover: CoverReference?
}

public struct AudiobookFormat: Codable, Hashable, Sendable {
    public var uuid: String
    public var filepath: String?
    public var missing: Bool?
    public var fingerprint: String?
    /// Seconds.
    public var duration: Double?
    public var fileSize: Int?
    public var identifiers: [Identifier]
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?
    /// 3.x only: the square art. See `Book.coverReference(for:)`.
    public var cover: CoverReference?
}

/// The aligned EPUB: text plus embedded audio plus SMIL media overlays.
public struct ReadaloudFormat: Codable, Hashable, Sendable {
    public var uuid: String
    public var filepath: String?
    public var missing: Bool?
    public var isEpub2: Bool?
    /// Alignment pipeline state: CREATED, QUEUED, PROCESSING, STOPPED, ERROR, ALIGNED.
    public var status: String?
    public var currentStage: String?
    public var stageProgress: Double?
    public var queuePosition: Int?
    public var fingerprint: String?
    public var pageCount: Int?
    public var duration: Double?
    public var fileSize: Int?
    public var identifiers: [Identifier]
    public var createdAt: FlexibleDate?
    public var updatedAt: FlexibleDate?
    /// 3.x only. See `Book.coverReference(for:)`.
    public var cover: CoverReference?

    /// Only an `ALIGNED` readaloud has finished the pipeline; the rest are
    /// mid-flight or failed.
    ///
    /// Note that this is NOT sufficient to conclude the book has usable
    /// narration. Observed on a real server: when the aligner cannot locate a
    /// chapter's text in the transcript — which happens when the audio covers
    /// only part of the book, or the spine documents are far larger than the
    /// tracks — it writes the sentence markup, records `media:duration` of
    /// 00:00:00, attaches no media overlays at all, and still reports ALIGNED.
    /// The only trustworthy test is whether the downloaded EPUB yields a
    /// non-empty timeline.
    public var isAligned: Bool { status == "ALIGNED" }
}

public extension Book {
    /// How long the book's narration runs, in seconds, where it has any.
    ///
    /// The read-along's length first, then the audiobook's: the read-along is
    /// what the reader hears in the app, and the detail badge leads with it
    /// too. Five sites used to spell this chain out inline, two of them the
    /// other way round, so the library sort, the widget and CarPlay could
    /// disagree about the length of one book.
    var narrationDuration: Double? {
        readaloud?.duration ?? audiobook?.duration
    }

    /// The 3.x cover for a shape, when the book carries a usable one.
    ///
    /// The same choice 3.x's own cover route makes and its web UI draws:
    /// square is the audiobook's art; portrait is the ebook's, else the
    /// read-along's — and an unusable ebook reference falls through to the
    /// read-along's rather than ending the search.
    ///
    /// The one place the order is written. `LibraryService.coverData(for:…)`
    /// fetches by it and `CoverCache` names its files by it, and the two used
    /// to spell it out separately: a key naming one image while the fetch
    /// brought back another would file the wrong art under a name that looks
    /// right for as long as the cache lasts.
    ///
    /// nil on 2.x, whose JSON has no `cover` keys, and on a row cached by
    /// 1.2.0 until the next refresh: `LibraryStore` keeps a re-encoding of
    /// this struct rather than the server's bytes, so a field this version
    /// added is absent from every older row.
    ///
    /// - Parameter fallback: whether a portrait with no art of its own may be
    ///   answered with the square art — the uuid route's portrait-to-square
    ///   404 fallback, decided from the book instead of a round trip. Ignored
    ///   for a square, which the uuid route never answers with a portrait.
    func coverReference(
        for shape: LibraryService.CoverShape, fallback: Bool = false,
    ) -> CoverReference? {
        let candidates = switch shape {
        case .square: [audiobook?.cover]
        case .portrait: [ebook?.cover, readaloud?.cover] + (fallback ? [audiobook?.cover] : [])
        }
        return candidates.lazy.compactMap(\.self).first(where: \.isUsable)
    }

    /// Whether the book names a usable cover for either shape.
    ///
    /// Proof the row came from a 3.x catalogue: 2.x JSON has no `cover` keys,
    /// and a row cached by 1.2.0 lost them to the re-encoding. So a book that
    /// names art for one shape and not the other already carries the server's
    /// answer for the other — 3.x's uuid route chooses exactly as
    /// `coverReference(for:)` does and 404s where that finds nothing — and
    /// `LibraryService` gives that answer without asking. Decided from the
    /// book alone, so it is as right for a row held from before the refresh as
    /// for a fresh one, whatever detection has or has not said.
    ///
    /// An unusable hash names nothing. It is never fetched, so it cannot stand
    /// for the server having spoken, and such a book is asked for by uuid.
    var namesAnyCover: Bool {
        coverReference(for: .portrait) != nil || coverReference(for: .square) != nil
    }
}
