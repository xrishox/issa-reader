import Foundation
import Testing

@testable import IssaCore

@Suite("Series Ask resolution and Storyteller 3.x position decoding")
struct SeriesAskResolutionTests {
    private static let dummyURL = URL(fileURLWithPath: "/tmp/book.epub")

    private func makeBook(
        uuid: String,
        title: String = "A Novel",
        authors: [String] = ["Elena Vance"],
        language: String? = "en",
        series: [(uuid: String?, name: String, position: Any?, featured: Bool?)] = [],
        hasEbook: Bool = true,
        hasAudiobook: Bool = false,
        timestamp: Date? = nil,
    ) -> Book {
        var json: [String: Any] = [
            "uuid": uuid, "title": title,
            "authors": authors.enumerated().map { idx, name in
                ["uuid": "author-\(idx)-\(name)", "name": name]
            },
            "narrators": [], "creators": [], "collections": [], "identifiers": [],
            "tags": [],
            "series": series.map { entry -> [String: Any] in
                var row: [String: Any] = [
                    "uuid": entry.uuid ?? "series-\(entry.name.lowercased())",
                    "name": entry.name,
                ]
                if let pos = entry.position { row["position"] = pos }
                if let featured = entry.featured { row["featured"] = featured }
                return row
            },
        ]
        if hasEbook {
            json["ebook"] = ["uuid": "ebook-\(uuid)", "filepath": "\(uuid).epub", "identifiers": []]
        }
        if hasAudiobook {
            json["audiobook"] = ["uuid": "audio-\(uuid)", "filepath": "\(uuid).m4b", "identifiers": []]
        }
        if let language { json["language"] = language }
        if let timestamp {
            json["position"] = [
                "timestamp": Int64(timestamp.timeIntervalSince1970 * 1000),
                "locator": ["href": "ch1.xhtml", "type": "application/xhtml+xml"],
            ]
        }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(Book.self, from: data)
    }

    @Test("Storyteller 3.x string series positions decode cleanly without dropping the book")
    func decodesStringPositions() {
        let b1 = makeBook(uuid: "b1", series: [(nil, "Saga", "1", nil)])
        let b15 = makeBook(uuid: "b15", series: [(nil, "Saga", " 1.5 ", nil)])
        let bad = makeBook(uuid: "bad", series: [(nil, "Saga", "prologue", nil)])
        #expect(b1.primarySeries?.position == 1.0)
        #expect(b15.primarySeries?.position == 1.5)
        #expect(bad.series.first?.position == nil)
    }

    @Test("includes whole numbers 1..<N and skips prequels (< 1) and decimal novellas")
    func wholeNumbersOnlySkipsPrequelsAndNovellas() {
        let prequel0 = makeBook(uuid: "p0", series: [(nil, "Saga", 0.0, nil)])
        let prequel01 = makeBook(uuid: "p01", series: [(nil, "Saga", 0.1, nil)])
        let prequel02 = makeBook(uuid: "p02", series: [(nil, "Saga", 0.2, nil)])
        let book1 = makeBook(uuid: "b1", series: [(nil, "Saga", 1.0, nil)])
        let novella15 = makeBook(uuid: "b15", series: [(nil, "Saga", 1.5, nil)])
        let book2 = makeBook(uuid: "b2", series: [(nil, "Saga", 2.0, nil)])
        let novella25 = makeBook(uuid: "b25", series: [(nil, "Saga", 2.5, nil)])
        let book3 = makeBook(uuid: "b3", series: [(nil, "Saga", 3.0, nil)])
        let book4 = makeBook(uuid: "b4", series: [(nil, "Saga", 4.0, nil)])
        let unnumbered = makeBook(uuid: "bx", series: [(nil, "Saga", nil, nil)])

        let catalogue = [prequel0, prequel01, prequel02, book1, novella15, book2, novella25, book3, book4, unnumbered]
        let resolved = SeriesGroup.earlierBooks(for: book3, in: catalogue) { _ in Self.dummyURL }

        #expect(resolved.currentNumber == 3)
        #expect(resolved.usable.map(\.book.uuid) == ["b1", "b2"])
        #expect(resolved.usable.map(\.number) == [1, 2])
        #expect(resolved.missing.isEmpty)

        // Reading a fractional novella, book 1, or prequel returns empty.
        #expect(SeriesGroup.earlierBooks(for: novella25, in: catalogue) { _ in Self.dummyURL }.usable.isEmpty)
        #expect(SeriesGroup.earlierBooks(for: book1, in: catalogue) { _ in Self.dummyURL }.usable.isEmpty)
        #expect(SeriesGroup.earlierBooks(for: prequel02, in: catalogue) { _ in Self.dummyURL }.usable.isEmpty)
    }

    @Test("separates downloaded usable volumes from missing undownloaded volumes and skips audiobook-only siblings")
    func separatesDownloadedAndMissing() {
        let b1 = makeBook(uuid: "b1", series: [(nil, "Saga", 1, nil)])
        let b2 = makeBook(uuid: "b2", series: [(nil, "Saga", 2, nil)])
        let b3AudioOnly = makeBook(uuid: "b3", series: [(nil, "Saga", 3, nil)], hasEbook: false, hasAudiobook: true)
        let b4 = makeBook(uuid: "b4", series: [(nil, "Saga", 4, nil)])

        let downloaded: Set<String> = ["b1", "b4"]
        let resolved = SeriesGroup.earlierBooks(for: b4, in: [b1, b2, b3AudioOnly, b4]) {
            downloaded.contains($0.uuid) ? Self.dummyURL : nil
        }

        #expect(resolved.usable.map(\.number) == [1])
        #expect(resolved.missing == [2]) // b3 is audiobook-only so never claimed "not downloaded"
    }

    @Test("deduplicates duplicate positions preferring downloaded then most recently read")
    func deduplicatesDuplicatePositions() {
        let b1Old = makeBook(uuid: "b1-old", series: [(nil, "Saga", 1, nil)], timestamp: Date(timeIntervalSince1970: 100))
        let b1Downloaded = makeBook(uuid: "b1-dl", series: [(nil, "Saga", 1, nil)], timestamp: Date(timeIntervalSince1970: 50))
        let b2 = makeBook(uuid: "b2", series: [(nil, "Saga", 2, nil)])

        let resolved = SeriesGroup.earlierBooks(for: b2, in: [b1Old, b1Downloaded, b2]) {
            ($0.uuid == "b1-dl" || $0.uuid == "b2") ? Self.dummyURL : nil
        }
        #expect(resolved.usable.map(\.book.uuid) == ["b1-dl"])
        #expect(resolved.missing.isEmpty)
    }

    @Test("prefers featured series, matches by server UUID or name+author, and skips unrelated same-name series")
    func seriesIdentityAndFeaturedPreference() {
        let mist1 = makeBook(
            uuid: "m1", authors: ["Brandon Sanderson"], language: "en-US",
            series: [("uuid-cosmere", "Cosmere", 2, false), ("uuid-mist", "Mistborn", 1, true)],
        )
        let mist1Fr = makeBook(
            uuid: "m1-fr", authors: ["Brandon Sanderson"], language: "fr",
            series: [("uuid-mist", "Mistborn", 1, true)],
        )
        let storm1 = makeBook(
            uuid: "s1", authors: ["Brandon Sanderson"], language: "en",
            series: [("uuid-cosmere", "Cosmere", 1, false), ("uuid-storm", "Stormlight", 1, true)],
        )
        let unrelatedSameName = makeBook(
            uuid: "other-1", authors: ["Different Author"], language: "en",
            series: [("uuid-other", "Mistborn", 1, true)],
        )
        let duplicateRowBook = makeBook(
            uuid: "m2-dup", authors: ["Brandon Sanderson"], language: "en",
            series: [("uuid-mist", "Mistborn", nil, false), ("uuid-mist", "Mistborn", 2, true)],
        )
        let mist3 = makeBook(
            uuid: "m3", authors: ["Brandon Sanderson"], language: "en",
            series: [("uuid-cosmere", "Cosmere", 5, false), ("uuid-mist", "Mistborn", 3, true)],
        )

        let resolved = SeriesGroup.earlierBooks(
            for: mist3, in: [mist1Fr, storm1, unrelatedSameName, mist1, duplicateRowBook, mist3],
        ) { _ in Self.dummyURL }

        #expect(resolved.currentNumber == 3)
        #expect(resolved.usable.map(\.book.uuid) == ["m1", "m2-dup"])
    }
}
