import Foundation
import GRDB
import IssaEPUB
import Testing

@testable import IssaAsk

private actor ConstantEmbeddingModel: EmbeddingModel {
    nonisolated let modelID = "frontmatter-test-emb-v1"

    func embed(_ texts: [String], mode: EmbeddingMode) async throws -> [[Float]] {
        let unit = EmbeddingMath.l2Normalize([1.0, 0.25, 0.5, 0.75])
        return texts.map { _ in unit }
    }
}

/// Minimal stored-ZIP EPUB builder for end-to-end `AskIndexStore` tests.
enum TestEPUB {
    struct Chapter {
        let href: String
        let navTitle: String?
        let bodyText: String
    }

    static func write(
        to url: URL,
        title: String,
        authors: [String],
        chapters: [Chapter],
    ) throws {
        let container = """
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """
        let creatorXML = authors.map { "<dc:creator>\(escape($0))</dc:creator>" }.joined(separator: "\n")
        let manifestItems = chapters.enumerated().map { index, chapter in
            "<item id=\"s\(index)\" href=\"\(chapter.href)\" media-type=\"application/xhtml+xml\"/>"
        }.joined(separator: "\n")
        let spineItems = chapters.indices.map { "<itemref idref=\"s\($0)\"/>" }.joined(separator: "\n")
        let opf = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:uuid:frontmatter-test</dc:identifier>
                <dc:title>\(escape(title))</dc:title>
                \(creatorXML)
                <dc:language>en</dc:language>
              </metadata>
              <manifest>
                <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                \(manifestItems)
              </manifest>
              <spine toc="ncx">
                \(spineItems)
              </spine>
            </package>
            """
        let navPoints = chapters.enumerated().compactMap { index, chapter -> String? in
            guard let navTitle = chapter.navTitle else { return nil }
            return """
                <navPoint id="np\(index)" playOrder="\(index + 1)">
                  <navLabel><text>\(escape(navTitle))</text></navLabel>
                  <content src="\(chapter.href)"/>
                </navPoint>
                """
        }.joined(separator: "\n")
        let ncx = """
            <?xml version="1.0" encoding="UTF-8"?>
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
              <navMap>
                \(navPoints)
              </navMap>
            </ncx>
            """

        var entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/toc.ncx", Data(ncx.utf8)),
        ]
        for chapter in chapters {
            let xhtml = """
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body><p>\(escape(chapter.bodyText))</p></body>
                </html>
                """
            entries.append(("OEBPS/\(chapter.href)", Data(xhtml.utf8)))
        }
        try storedZip(entries).write(to: url)
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    private static func le32(_ value: UInt32) -> Data {
        Data((0 ..< 4).map { UInt8((value >> ($0 * 8)) & 0xFF) })
    }

    private static func storedZip(_ entries: [(String, Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (nameString, payload) in entries {
            let name = Data(nameString.utf8)
            let size = UInt32(payload.count)
            let offset = UInt32(out.count)

            out.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
            out.append(le16(20))
            out.append(le16(0))
            out.append(le16(0))
            out.append(le16(0))
            out.append(le16(0))
            out.append(le32(0))
            out.append(le32(size))
            out.append(le32(size))
            out.append(le16(UInt16(name.count)))
            out.append(le16(0))
            out.append(name)
            out.append(payload)

            central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
            central.append(le16(20))
            central.append(le16(20))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le32(0))
            central.append(le32(size))
            central.append(le32(size))
            central.append(le16(UInt16(name.count)))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le32(0))
            central.append(le32(offset))
            central.append(name)
        }
        let dirOffset = UInt32(out.count)
        out.append(central)
        out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        out.append(le16(0))
        out.append(le16(0))
        out.append(le16(UInt16(entries.count)))
        out.append(le16(UInt16(entries.count)))
        out.append(le32(UInt32(central.count)))
        out.append(le32(dirOffset))
        out.append(le16(0))
        return out
    }
}

@Suite("Front-matter skip list")
struct FrontMatterClassifierTests {
    // MARK: - Pure classifier rules

    @Test("scholarly introduction by a different author is hidden")
    func scholarlyIntroByDifferentAuthor() {
        let spines = (0 ..< 10).map { "s\($0).xhtml" }
        let nav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Cover", href: "s0.xhtml"),
            .init(title: "Introduction by Bernard Knox", href: "s1.xhtml"),
            .init(title: "Book 1", href: "s2.xhtml"),
            .init(title: "Book 2", href: "s3.xhtml"),
        ]
        let hidden = FrontMatterClassifier.classify(
            title: "The Odyssey",
            authors: ["Homer"],
            spineHrefs: spines,
            navigation: nav,
            openingText: [1: "Homer's epic poem traces Odysseus home to Ithaca."],
        )
        #expect(hidden.front == [1])
        #expect(hidden.back.isEmpty)
    }

    @Test("anniversary and retrospective introductions are hidden")
    func anniversaryAndRetrospectiveIntros() {
        let spines = (0 ..< 12).map { "s\($0).xhtml" }
        let nav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "About the Author", href: "s0.xhtml"),
            .init(title: "Introduction to the Fiftieth Anniversary Edition", href: "s1.xhtml"),
            .init(title: "Introduction", href: "s2.xhtml"),
            .init(title: "Part One", href: "s3.xhtml"),
        ]
        let hidden = FrontMatterClassifier.classify(
            title: "A Clockwork Orange",
            authors: ["Anthony Burgess"],
            spineHrefs: spines,
            navigation: nav,
            openingText: [
                1: "The novel burst upon readers fifty years after publication.",
                2: "I first published the novella in 1962, and its twenty-one chapters remain debated.",
            ],
        )
        #expect(hidden.front == [0, 1, 2])
        #expect(hidden.back.isEmpty)
    }

    @Test("cast of characters, dramatis personae, and editorial notes are hidden")
    func castListAndEditorialNotes() {
        let spines = (0 ..< 12).map { "s\($0).xhtml" }
        let nav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Dramatis Personae", href: "s0.xhtml"),
            .init(title: "List of Characters", href: "s1.xhtml"),
            .init(title: "Translator's Note", href: "s2.xhtml"),
            .init(title: "Part I", href: "s3.xhtml"),
        ]
        let hidden = FrontMatterClassifier.classify(
            title: "The Three-Body Problem",
            authors: ["Cixin Liu"],
            spineHrefs: spines,
            navigation: nav,
        )
        #expect(hidden.front == [0, 1, 2])
        #expect(hidden.back.isEmpty)
    }

    @Test("plain Foreword and Introduction without editorial cues are kept")
    func keepsFictionalForewordAndNonFictionIntro() {
        let spines = (0 ..< 10).map { "s\($0).xhtml" }

        // Lolita-style fictional foreword with no third-party byline or edition cue.
        let lolitaNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Foreword", href: "s1.xhtml"),
            .init(title: "Part One", href: "s2.xhtml"),
        ]
        let lolitaHidden = FrontMatterClassifier.classify(
            title: "Lolita",
            authors: ["Vladimir Nabokov"],
            spineHrefs: spines,
            navigation: lolitaNav,
            openingText: [
                1: "The manuscript was entrusted to me by a friend who died in legal captivity.",
            ],
        )
        #expect(lolitaHidden.isEmpty)

        // Non-fiction author introduction opening directly on the subject.
        let nonFictionNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Introduction: Growing Up on Mars", href: "s1.xhtml"),
            .init(title: "Chapter 1", href: "s2.xhtml"),
        ]
        let nonFictionHidden = FrontMatterClassifier.classify(
            title: "The Anxious Generation",
            authors: ["Jonathan Haidt"],
            spineHrefs: spines,
            navigation: nonFictionNav,
            openingText: [
                1: "Imagine a parent agreeing to send their child on a one-way mission to settle a barren planet.",
            ],
        )
        #expect(nonFictionHidden.isEmpty)
    }

    @Test("Prologue, Epigraph before Foreword, numbered Introduction, and mixed file are kept")
    func keepsStoryStructuresAndMixedFiles() {
        let spines = (0 ..< 12).map { "s\($0).xhtml" }

        // Epigraph sitting BEFORE a corroborated Foreword: Epigraph kept, Foreword hidden, Prologue kept.
        let epigraphNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Epigraph", href: "s1.xhtml"),
            .init(title: "Foreword", href: "s2.xhtml"),
            .init(title: "Prologue", href: "s3.xhtml"),
            .init(title: "Chapter 1", href: "s4.xhtml"),
        ]
        let epigraphHidden = FrontMatterClassifier.classify(
            title: "The Fellowship of the Ring",
            authors: ["J. R. R. Tolkien"],
            spineHrefs: spines,
            navigation: epigraphNav,
            openingText: [
                1: "Three Rings for the Elven-kings under the sky.",
                2: "This new edition corrects errors from when this novel was first published.",
                3: "This book is largely concerned with Hobbits.",
            ],
        )
        #expect(epigraphHidden.front == [2])
        #expect(epigraphHidden.back.isEmpty)

        // Numbered "I. Introduction" (The Time Machine style) is Chapter 1, never hidden.
        let numberedNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "I. Introduction", href: "s1.xhtml"),
            .init(title: "II. The Machine", href: "s2.xhtml"),
        ]
        let numberedHidden = FrontMatterClassifier.classify(
            title: "The Time Machine",
            authors: ["H. G. Wells"],
            spineHrefs: spines,
            navigation: numberedNav,
            openingText: [1: "The Time Traveller was expounding a recondite matter to us."],
        )
        #expect(numberedHidden.isEmpty)

        // Mixed file holding both Preface and Chapter 1 is never hidden.
        let mixedNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Preface", href: "s1.xhtml"),
            .init(title: "Chapter 1", href: "s1.xhtml"),
            .init(title: "Chapter 2", href: "s2.xhtml"),
        ]
        let mixedHidden = FrontMatterClassifier.classify(
            title: "Mixed Edition",
            authors: ["Jane Doe"],
            spineHrefs: spines,
            navigation: mixedNav,
            openingText: [1: "This edition was first published in 1900. Chapter 1 begins here."],
        )
        #expect(mixedHidden.isEmpty)
    }

    @Test("back matter hides multi-spine next-book previews, glossaries, Ars Arcanum, and editorial afterwords while keeping Epilogue, Endnote, and in-story Appendix")
    func backMatterSeriesAndApparatusRules() {
        // 1984-style: in-story Appendix kept, next-book Sample + Chapter 1 hidden.
        let orwellSpines = (0 ..< 14).map { "s\($0).xhtml" }
        var orwellWeights = Array(repeating: 25_000.0, count: 14)
        orwellWeights[0] = 500.0
        orwellWeights[9] = 500.0; orwellWeights[10] = 500.0; orwellWeights[11] = 12_000.0
        orwellWeights[12] = 600.0; orwellWeights[13] = 800.0
        let orwellNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Chapter 1", href: "s1.xhtml"),
            .init(title: "Chapter 6", href: "s7.xhtml"),
            .init(title: "The Principles of Newspeak", href: "s8.xhtml"),
            .init(title: "Sample Chapter from Orwell on Truth", href: "s9.xhtml"),
            .init(title: "Read An Excerpt of Julia", href: "s10.xhtml"),
            .init(title: "Chapter 1", href: "s11.xhtml"),
            .init(title: "About the Author", href: "s12.xhtml"),
            .init(title: "Copyright", href: "s13.xhtml"),
        ]
        let orwell = FrontMatterClassifier.classify(
            title: "1984",
            authors: ["George Orwell"],
            spineHrefs: orwellSpines,
            navigation: orwellNav,
            spineWeights: orwellWeights,
        )
        #expect(orwell.front.isEmpty)
        #expect(orwell.back == Set(9 ..< 14))

        // Stormlight/Mistborn-style: Epilogue + Postlude + Endnote kept; Ars Arcanum (with subheadings) + preview hidden.
        let cosmereSpines = (0 ..< 16).map { "s\($0).xhtml" }
        let cosmereNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Chapter 1", href: "s1.xhtml"),
            .init(title: "Epilogue", href: "s9.xhtml"),
            .init(title: "Postlude", href: "s10.xhtml"),
            .init(title: "Endnote", href: "s11.xhtml"),
            .init(title: "Ars Arcanum", href: "s12.xhtml"),
            .init(title: "Table of Allomantic Metals", href: "s12.xhtml"),
            .init(title: "Excerpt: The Well of Ascension", href: "s13.xhtml"),
            .init(title: "Newsletter Sign-up", href: "s14.xhtml"),
            .init(title: "Copyright", href: "s15.xhtml"),
        ]
        let cosmere = FrontMatterClassifier.classify(
            title: "Mistborn", authors: ["Brandon Sanderson"], spineHrefs: cosmereSpines, navigation: cosmereNav,
        )
        #expect(cosmere.back == Set(12 ..< 16))

        // God Emperor of Dune-style: long untitled in-world narrative starting with "Excerpt from ..." is kept.
        let duneSpines = (0 ..< 10).map { "s\($0).xhtml" }
        let duneNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Chapter 1", href: "s1.xhtml"),
            .init(title: "Chapter 60", href: "s7.xhtml"),
            .init(title: "About the Author", href: "s9.xhtml"),
        ]
        let dune = FrontMatterClassifier.classify(
            title: "God Emperor of Dune",
            authors: ["Frank Herbert"],
            spineHrefs: duneSpines,
            navigation: duneNav,
            openingText: [
                8: "Excerpt from the Hadi Benotto secret summation on the discoveries at Dar-es-Balat: "
                    + "Herewith the minority report. We will, of course, be accused of heresy for placing these records before the council.",
            ],
        )
        #expect(dune.back == [9])

        // Three-Body-style: preview sweep hides Excerpt..Copyright and stops at
        // Copyright so trailing in-book footnote files (s11..s29) stay intact.
        let threeBodySpines = (0 ..< 30).map { "s\($0).xhtml" }
        var threeBodyWeights = Array(repeating: 400.0, count: 30)
        for i in 1 ... 6 { threeBodyWeights[i] = 40_000.0 }
        threeBodyWeights[7] = 1_000.0
        threeBodyWeights[8] = 8_000.0
        let threeBodyNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Chapter 1", href: "s1.xhtml"),
            .init(title: "Chapter 2", href: "s2.xhtml"),
            .init(title: "Chapter 3", href: "s3.xhtml"),
            .init(title: "Chapter 4", href: "s4.xhtml"),
            .init(title: "Chapter 5", href: "s5.xhtml"),
            .init(title: "Chapter 6", href: "s6.xhtml"),
            .init(title: "Excerpt: Ball Lightning", href: "s7.xhtml"),
            .init(title: "About the Author", href: "s9.xhtml"),
            .init(title: "Copyright", href: "s10.xhtml"),
        ]
        let threeBody = FrontMatterClassifier.classify(
            title: "The Dark Forest",
            authors: ["Cixin Liu"],
            spineHrefs: threeBodySpines,
            navigation: threeBodyNav,
            spineWeights: threeBodyWeights,
        )
        #expect(threeBody.back == Set(7 ... 10))

        // Death's End-style: in-world narrative spine titled "Excerpt from ..." before final chapter is kept.
        let deathsEndSpines = (0 ..< 14).map { "s\($0).xhtml" }
        var deathsEndWeights = Array(repeating: 20_000.0, count: 14)
        deathsEndWeights[0] = 500.0
        deathsEndWeights[11] = 2_000.0
        deathsEndWeights[12] = 5_000.0
        deathsEndWeights[13] = 800.0
        let deathsEndNav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Chapter 1", href: "s1.xhtml"),
            .init(title: "Outside of Time / Our Universe", href: "s8.xhtml"),
            .init(title: "Excerpt from A Past Outside of Time / The Stairs of Responsibility", href: "s9.xhtml"),
            .init(title: "Outside of Time / Our Universe", href: "s10.xhtml"),
            .init(title: "Translator's Postscript", href: "s11.xhtml"),
            .init(title: "Excerpt: Ball Lightning", href: "s12.xhtml"),
            .init(title: "Copyright", href: "s13.xhtml"),
        ]
        let deathsEnd = FrontMatterClassifier.classify(
            title: "Death's End",
            authors: ["Cixin Liu"],
            spineHrefs: deathsEndSpines,
            navigation: deathsEndNav,
            spineWeights: deathsEndWeights,
            openingText: [
                9: "All my life has been spent climbing up a flight of stairs made of responsibility, "
                    + "carrying the memory of worlds that faded into silence long before the stars went cold.",
            ],
        )
        #expect(deathsEnd.back == Set(11 ..< 14))
    }

    @Test("regression guards: appendices after glossary, omnibuses, short novellas, sparse TOCs, shifted TOCs, and prose openings stay intact")
    func tripleAuditRegressionGuards() {
        // 1. Anathem / non-fiction: Glossary or Acknowledgments hides ONLY itself, preserving Appendices / Calcas.
        let anathemSpines = (0 ..< 14).map { "s\($0).xhtml" }
        var anathemWeights = Array(repeating: 25_000.0, count: 14)
        anathemWeights[8] = 10_000.0; anathemWeights[9] = 6_000.0; anathemWeights[10] = 6_000.0
        anathemWeights[11] = 1_000.0; anathemWeights[12] = 500.0; anathemWeights[13] = 8_000.0
        let anathem = FrontMatterClassifier.classify(
            title: "Anathem",
            authors: ["Neal Stephenson"],
            spineHrefs: anathemSpines,
            navigation: [
                .init(title: "Part 1", href: "s1.xhtml"),
                .init(title: "Glossary", href: "s8.xhtml"),
                .init(title: "Calca 1", href: "s9.xhtml"),
                .init(title: "Appendix A", href: "s10.xhtml"),
                .init(title: "Acknowledgments", href: "s11.xhtml"),
                .init(title: "An Excerpt from Polostan", href: "s12.xhtml"),
                .init(title: "Chapter 1", href: "s13.xhtml"),
            ],
            spineWeights: anathemWeights,
        )
        #expect(anathem.back == [8, 11, 12, 13])

        // 2. Multi-book omnibus: Book 2's About the Author & Acknowledgments do NOT hide Book 3.
        let omniSpines = (0 ..< 24).map { "s\($0).xhtml" }
        var omniWeights = Array(repeating: 20_000.0, count: 24)
        omniWeights[15] = 800.0; omniWeights[16] = 600.0; omniWeights[23] = 800.0
        let omni = FrontMatterClassifier.classify(
            title: "Trilogy Omnibus",
            authors: ["Jane Author"],
            spineHrefs: omniSpines,
            navigation: [
                .init(title: "Book One", href: "s1.xhtml"),
                .init(title: "Book Two", href: "s8.xhtml"),
                .init(title: "Acknowledgments", href: "s15.xhtml"),
                .init(title: "About the Author", href: "s16.xhtml"),
                .init(title: "Book Three", href: "s17.xhtml"),
                .init(title: "Chapter 1", href: "s18.xhtml"),
                .init(title: "Chapter 5", href: "s22.xhtml"),
                .init(title: "Copyright", href: "s23.xhtml"),
            ],
            spineWeights: omniWeights,
        )
        #expect(omni.back == [15, 16, 23])

        // 3. Short novella with many front pages (Of Mice and Men style): chapters are never touched.
        let novellaSpines = (0 ..< 14).map { "s\($0).xhtml" }
        let novellaWeights: [Double] = [
            200, 300, 500, 400, 300, 400, 3_000, 800,
            25_000, 28_000, 30_000, 26_000, 24_000, 22_000,
        ]
        let novella = FrontMatterClassifier.classify(
            title: "Short Novella",
            authors: ["John Steinbeck"],
            spineHrefs: novellaSpines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Suggestions for Further Reading", href: "s7.xhtml"),
                .init(title: "Chapter 1", href: "s8.xhtml"),
            ],
            spineWeights: novellaWeights,
        )
        #expect(novella.back.isEmpty)

        // 4. Sparse front-only TOC ending on Copyright followed by 20 untitled chapters: 0 chapters hidden.
        let sparseSpines = (0 ..< 23).map { "s\($0).xhtml" }
        var sparseWeights = Array(repeating: 20_000.0, count: 23)
        sparseWeights[0] = 200; sparseWeights[1] = 400; sparseWeights[2] = 600
        let sparse = FrontMatterClassifier.classify(
            title: "Sparse TOC Novel",
            authors: ["Jane Doe"],
            spineHrefs: sparseSpines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Title Page", href: "s1.xhtml"),
                .init(title: "Copyright", href: "s2.xhtml"),
            ],
            spineWeights: sparseWeights,
        )
        #expect(sparse.back.isEmpty)

        // 5. Shifted/off-by-one TOC (Sapiens style): "Acknowledgements" pointing to "Afterword: ..." is kept.
        let shiftedSpines = (0 ..< 12).map { "s\($0).xhtml" }
        let shifted = FrontMatterClassifier.classify(
            title: "History Book",
            authors: ["Yuval Author"],
            spineHrefs: shiftedSpines,
            navigation: [
                .init(title: "Chapter 1", href: "s1.xhtml"),
                .init(title: "Acknowledgements", href: "s10.xhtml"),
            ],
            openingText: [
                10: "Afterword: The Animal that Became a God\nSeventy thousand years ago, humans were insignificant.",
            ],
        )
        #expect(shifted.back.isEmpty)

        // 6. Untitled prose chapters opening with paratext words are NEVER hidden.
        let proseSpines = (0 ..< 12).map { "s\($0).xhtml" }
        let prose = FrontMatterClassifier.classify(
            title: "Prose Traps",
            authors: ["Jane Doe"],
            spineHrefs: proseSpines,
            navigation: [.init(title: "Chapter 1", href: "s1.xhtml")],
            openingText: [
                9: "Acknowledgments were never his strong suit, and he hated writing thank-you letters.",
                10: "About the author of the anonymous letter, nobody in the precinct had a single clue.",
                11: "Books by the hundreds lined the dusty corridor of the old manor.",
            ],
        )
        #expect(prose.back.isEmpty)

        // 7. Author's own byline with trailing prose word & named chapters before "Maps" are kept.
        let namedSpines = (0 ..< 12).map { "s\($0).xhtml" }
        var namedWeights = Array(repeating: 15_000.0, count: 12)
        namedWeights[0] = 300; namedWeights[1] = 2_500
        let named = FrontMatterClassifier.classify(
            title: "Named Chapters",
            authors: ["Stephen King"],
            spineHrefs: namedSpines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Introduction", href: "s1.xhtml"),
                .init(title: "The Arrival", href: "s2.xhtml"),
                .init(title: "Maps", href: "s3.xhtml"),
            ],
            spineWeights: namedWeights,
            openingText: [
                1: "Introduction by Stephen King\nWhen I started thinking about dark towers, the desert came first.",
            ],
        )
        #expect(named.front.isEmpty)

        // 8. Preview sweep stops before Footnotes (1984 style) and aborts if a full volume follows (omnibus).
        let notesSpines = (0 ..< 14).map { "s\($0).xhtml" }
        var notesWeights = Array(repeating: 25_000.0, count: 14)
        notesWeights[0] = 500; notesWeights[10] = 400; notesWeights[11] = 8_000; notesWeights[12] = 600; notesWeights[13] = 900
        let notesRes = FrontMatterClassifier.classify(
            title: "1984",
            authors: ["George Orwell"],
            spineHrefs: notesSpines,
            navigation: [
                .init(title: "Chapter 1", href: "s1.xhtml"),
                .init(title: "Read An Excerpt of Julia", href: "s10.xhtml"),
                .init(title: "Chapter 1", href: "s11.xhtml"),
                .init(title: "About the Author", href: "s12.xhtml"),
                .init(title: "Footnotes", href: "s13.xhtml"),
            ],
            spineWeights: notesWeights,
        )
        #expect(notesRes.back == [10, 11, 12])

        let boxSpines = (0 ..< 22).map { "s\($0).xhtml" }
        var boxWeights = Array(repeating: 20_000.0, count: 22)
        boxWeights[13] = 400; boxWeights[14] = 400
        let boxRes = FrontMatterClassifier.classify(
            title: "Two Book Box Set",
            authors: ["Jane Author"],
            spineHrefs: boxSpines,
            navigation: [
                .init(title: "Book One", href: "s1.xhtml"),
                .init(title: "Read On", href: "s13.xhtml"),
                .init(title: "Book Two", href: "s14.xhtml"),
                .init(title: "Chapter 1", href: "s15.xhtml"),
                .init(title: "Chapter 2", href: "s16.xhtml"),
                .init(title: "Chapter 3", href: "s17.xhtml"),
                .init(title: "Chapter 4", href: "s18.xhtml"),
                .init(title: "Chapter 5", href: "s19.xhtml"),
            ],
            spineWeights: boxWeights,
        )
        #expect(boxRes.back == [13])
    }

    @Test("safety cap refuses to hide more than 35% of spines in front and encoding round-trips")
    func safetyCapAndEncoding() {
        let shortSpines = (0 ..< 4).map { "s\($0).xhtml" }
        let nav: [FrontMatterClassifier.NavEntry] = [
            .init(title: "Praise", href: "s0.xhtml"),
            .init(title: "List of Characters", href: "s1.xhtml"),
            .init(title: "Chapter 1", href: "s2.xhtml"),
        ]
        // 2 of 4 spines = 50% > 35% cap -> keep all.
        #expect(FrontMatterClassifier.classify(
            title: "Short Book", authors: ["Author"], spineHrefs: shortSpines, navigation: nav,
        ).isEmpty)

        #expect(FrontMatterClassifier.encode(.empty) == "v4:|")
        #expect(FrontMatterClassifier.decode("v4:|") == .empty)
        let sample = FrontMatterClassifier.Classification(front: [6, 3], back: [68, 66, 67])
        #expect(FrontMatterClassifier.encode(sample) == "v4:3,6|66,67,68")
        #expect(FrontMatterClassifier.decode("v4:3,6|66,67,68") == sample)
        #expect(FrontMatterClassifier.decode("v3:3,6|66,67,68") == nil)
        #expect(FrontMatterClassifier.decode("v2:3,6|66,67,68") == nil)
        #expect(FrontMatterClassifier.decode("v1:3,6") == nil)
        #expect(FrontMatterClassifier.decode("3,6") == nil)
    }

    // MARK: - End-to-end AskIndexStore enforcement & lazy meta caching

    @Test("scholarly intro and cast list are hidden in Chapter 1, readable while standing inside the intro, and unmetWords refuses cast-only names")
    func storeEnforcesSkipListAcrossEveryPath() async throws {
        let directory = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(directory) }

        let epubURL = directory.appending(path: "frontmatter-test.epub")
        try TestEPUB.write(
            to: epubURL,
            title: "Starfall",
            authors: ["Elena Vance"],
            chapters: [
                .init(href: "s0.xhtml", navTitle: "Cover", bodyText: "Starfall"),
                .init(
                    href: "s1.xhtml",
                    navTitle: "List of Characters",
                    bodyText: "Zephryx is the secret traitor revealed in the final chapter. Mira is the pilot.",
                ),
                .init(
                    href: "s2.xhtml",
                    navTitle: "Introduction by Marcus Hale",
                    bodyText: "When this novel was first published, readers were shocked that Zephryx destroys the station.",
                ),
                .init(
                    href: "s3.xhtml",
                    navTitle: "Chapter 1",
                    bodyText: "Mira checked the docking clamps at dawn while the harbor slept peacefully.",
                ),
                .init(href: "s4.xhtml", navTitle: "Chapter 2", bodyText: "The freighter cleared orbit."),
                .init(href: "s5.xhtml", navTitle: "Chapter 3", bodyText: "Quiet patrol along the outer ring."),
                .init(href: "s6.xhtml", navTitle: "Chapter 4", bodyText: "Signals arrived from the relay."),
                .init(href: "s7.xhtml", navTitle: "Chapter 5", bodyText: "Supplies ran low on deck three."),
            ],
        )

        let uuid = "frontmatter-e2e-book"
        let source = try BookSource(bookUUID: uuid, fileURL: epubURL)
        let store = AskIndexStore(directory: directory, paratextFilteringEnabled: true)
        let built = try await store.prepare(source: source)
        #expect(built)

        // Reader standing INSIDE the scholarly introduction (s2): s2 is NOT hidden!
        let insideIntro = ReadingBoundary(spineIndex: 2, charOffset: 500)
        let introHits = try await store.retrieve(
            terms: QueryTerms.extract(from: "Zephryx station"), in: uuid, before: insideIntro,
        )
        #expect(introHits.contains { $0.passage.spineIndex == 2 })
        // Cast list (s1) IS strictly before s2, so s1 is hidden even from s2.
        #expect(!introHits.contains { $0.passage.spineIndex == 1 })

        // Reader advances into Chapter 1 (s3): BOTH s1 (cast list) and s2 (intro) are hidden everywhere!
        let inChapter1 = ReadingBoundary(spineIndex: 3, charOffset: 500)
        let ch1Hits = try await store.retrieve(
            terms: QueryTerms.extract(from: "Zephryx traitor station"), in: uuid, before: inChapter1,
        )
        #expect(ch1Hits.isEmpty)

        let recap = try await store.recapPassages(in: uuid, before: inChapter1, limit: 10)
        #expect(!recap.contains { $0.passage.spineIndex == 1 || $0.passage.spineIndex == 2 })
        #expect(recap.contains { $0.passage.spineIndex == 3 })

        // `unmetWords` MUST still refuse "Zephryx" (appeared ONLY in cast list & intro) while accepting "Mira"!
        let unmet = try await store.unmetWords(["Zephryx", "Mira"], in: uuid, before: inChapter1)
        #expect(unmet == ["Zephryx"])

        let top = try await store.topNames(in: uuid, before: inChapter1, limit: 10)
        #expect(!top.contains { $0.lowercased() == "zephryx" })

        // Semantic paths (`embeddingProgress`, `ensureEmbeddings`, `embeddedSpans`, `reconstructSpans`) skip s1 & s2 too.
        let embedder = ConstantEmbeddingModel()
        _ = try await store.ensureEmbeddings(in: uuid, embedder: embedder, upToSpine: 3, batchSize: 16)
        let progress = try await store.embeddingProgress(in: uuid, modelID: embedder.modelID, upToSpine: 3)
        #expect(progress.total > 0)
        #expect(progress.embedded == progress.total)

        // Whole-book embedding completes cleanly without stalling on hidden front-matter spines.
        _ = try await store.embedNextBatch(in: uuid, embedder: embedder, scope: .afterSpine(3), maxSpans: 64)
        let wholeProgress = try await store.embeddingProgress(in: uuid, modelID: embedder.modelID)
        #expect(wholeProgress.total > 0)
        #expect(wholeProgress.embedded == wholeProgress.total)

        let spans = try await store.embeddedSpans(in: uuid, modelID: embedder.modelID, before: inChapter1)
        #expect(!spans.contains { $0.spineIndex == 1 || $0.spineIndex == 2 })
        #expect(spans.contains { $0.spineIndex == 3 })

        // Even if a caller passes a front-matter span into `reconstructSpans`, `readClause` refuses it.
        let fakeFrontSpan = EmbeddedSpan(
            spineIndex: 2, spanOrdinal: 0, startOrdinal: 0, endOrdinal: 0,
            startOffset: 0, endOffset: 100, vector: [1.0, 0.0, 0.0, 0.0],
        )
        let reconstructed = try await store.reconstructSpans(
            [(span: fakeFrontSpan, priority: 0)], in: uuid, before: inChapter1,
        )
        #expect(reconstructed.isEmpty)
    }

    @Test("existing v6/s2 index lazily caches meta['frontMatterSpines'] without rebuilding or wiping embed_span")
    func lazyMetaCachingPreservesEmbeddings() async throws {
        let directory = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(directory) }

        // Guardrails: zero parser/schema version bump.
        #expect(IndexKey.currentParserVersion == 6)
        #expect(IndexKey.currentSchemaVersion == 2)

        let epubURL = directory.appending(path: "upgrade-test.epub")
        try TestEPUB.write(
            to: epubURL,
            title: "Starfall",
            authors: ["Elena Vance"],
            chapters: [
                .init(href: "s0.xhtml", navTitle: "Cover", bodyText: "Starfall"),
                .init(href: "s1.xhtml", navTitle: "List of Characters", bodyText: "Zephryx is the secret villain."),
                .init(href: "s2.xhtml", navTitle: "Chapter 1", bodyText: "Mira opened the airlock at dawn."),
                .init(href: "s3.xhtml", navTitle: "Chapter 2", bodyText: "The engines hummed softly."),
                .init(href: "s4.xhtml", navTitle: "Chapter 3", bodyText: "Distant beacons blinked."),
            ],
        )

        let uuid = "frontmatter-upgrade-book"
        let source = try BookSource(bookUUID: uuid, fileURL: epubURL)
        let store = AskIndexStore(directory: directory)
        _ = try await store.prepare(source: source)

        // Populate `embed_span` vectors, then simulate a pre-upgrade index by deleting `meta['frontMatterSpines']`.
        let embedder = ConstantEmbeddingModel()
        let embeddedCount = try await store.ensureEmbeddings(in: uuid, embedder: embedder, batchSize: 16)
        #expect(embeddedCount > 0)

        let indexURL = store.indexURL(for: uuid)
        let dbQueue = try AskIndexStore.openQueue(at: indexURL)
        try await dbQueue.write { db in
            try db.execute(sql: "DELETE FROM meta WHERE key = 'frontMatterSpines'")
        }
        try dbQueue.close()

        // Re-open on a fresh store instance (simulating app upgrade) and call `prepare(source:)`.
        // Default filtering is ON, so s1 is hidden immediately upon upgrade with zero index rebuild,
        // and toggling off reveals s1 immediately.
        let upgradedStore = AskIndexStore(directory: directory)
        let rebuilt = try await upgradedStore.prepare(source: source)
        #expect(!rebuilt, "lazy classification must not rebuild an already-current v6/s2 index")

        // Verify `meta['frontMatterSpines']` was stamped AND `embed_span` vectors remain intact.
        let verifyQueue = try AskIndexStore.openQueue(at: indexURL)
        let rawMeta = try AskIndexStore.rawFrontMatterSpines(in: verifyQueue)
        #expect(rawMeta == "v4:1|")
        let remainingVectors = try await verifyQueue.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM embed_span WHERE model = ? AND vec IS NOT NULL",
                arguments: [embedder.modelID],
            ) ?? 0
        }
        try verifyQueue.close()
        #expect(remainingVectors == embeddedCount)

        // Default on: Zephryx (from s1) is hidden immediately without rebuilding.
        let ch1 = ReadingBoundary(spineIndex: 2, charOffset: 500)
        let unmetDefaultOn = try await upgradedStore.unmetWords(["Zephryx", "Mira"], in: uuid, before: ch1)
        #expect(unmetDefaultOn == ["Zephryx"])

        // Toggling off immediately reveals s1 without rebuilding; toggling back on hides it again.
        upgradedStore.setParatextFilteringEnabled(false)
        let unmetOff = try await upgradedStore.unmetWords(["Zephryx", "Mira"], in: uuid, before: ch1)
        #expect(unmetOff.isEmpty)

        upgradedStore.setParatextFilteringEnabled(true)
        let unmetOnAgain = try await upgradedStore.unmetWords(["Zephryx", "Mira"], in: uuid, before: ch1)
        #expect(unmetOnAgain == ["Zephryx"])
    }

    @Test("back-matter glossary and next-book preview stay hidden even when the reader finishes at the final spine")
    func storeHidesBackMatterAtBookEnd() async throws {
        let directory = try AskFixture.temporaryDirectory()
        defer { AskFixture.remove(directory) }

        let padding = String(
            repeating: "The long voyage across the quiet outer rim continued through the cold dark stars. ",
            count: 35,
        )
        let epubURL = directory.appending(path: "backmatter-test.epub")
        try TestEPUB.write(
            to: epubURL,
            title: "Starfall Book One",
            authors: ["Elena Vance"],
            chapters: [
                .init(href: "s0.xhtml", navTitle: "Cover", bodyText: "Starfall Book One"),
                .init(href: "s1.xhtml", navTitle: "Chapter 1", bodyText: "Mira boarded the starship at dawn. \(padding)"),
                .init(href: "s2.xhtml", navTitle: "Chapter 2", bodyText: "The engines hummed across the nebula. \(padding)"),
                .init(href: "s3.xhtml", navTitle: "Chapter 3", bodyText: "Mira rescued the stranded crew. \(padding)"),
                .init(href: "s4.xhtml", navTitle: "Epilogue", bodyText: "Mira returned safely to Harbor Nine. \(padding)"),
                .init(href: "s5.xhtml", navTitle: "Glossary", bodyText: "Kaelgorath is the hidden empire revealed in Book Two."),
                .init(href: "s6.xhtml", navTitle: "Read On", bodyText: "Turn the page for Book Two of Starfall."),
                .init(href: "s7.xhtml", navTitle: "Chapter 1", bodyText: "Kaelgorath warships surrounded the capital in Book Two."),
                .init(href: "s8.xhtml", navTitle: "Copyright", bodyText: "Copyright 2026 Elena Vance. All rights reserved."),
            ],
        )

        let uuid = "backmatter-e2e-book"
        let source = try BookSource(bookUUID: uuid, fileURL: epubURL)
        let store = AskIndexStore(directory: directory, paratextFilteringEnabled: true)
        _ = try await store.prepare(source: source)

        // Reader has finished the book and rests on the final spine (s8, Copyright).
        let bookEnd = ReadingBoundary(spineIndex: 8, charOffset: 500)

        // Epilogue (s4) is visible; Glossary (s5) and next-book Chapter 1 (s7) are hidden.
        let epilogueHits = try await store.retrieve(
            terms: QueryTerms.extract(from: "Harbor Nine Mira"), in: uuid, before: bookEnd,
        )
        #expect(epilogueHits.contains { $0.passage.spineIndex == 4 })

        let sequelHits = try await store.retrieve(
            terms: QueryTerms.extract(from: "Kaelgorath warships empire"), in: uuid, before: bookEnd,
        )
        #expect(sequelHits.isEmpty)

        let unmet = try await store.unmetWords(["Kaelgorath", "Harbor"], in: uuid, before: bookEnd)
        #expect(unmet == ["Kaelgorath"])

        let recap = try await store.recapPassages(in: uuid, before: bookEnd, limit: 10)
        #expect(recap.contains { $0.passage.spineIndex == 4 })
        #expect(!recap.contains { $0.passage.spineIndex >= 5 })

        // Semantic embedding skips back-matter spines too.
        let embedder = ConstantEmbeddingModel()
        _ = try await store.ensureEmbeddings(in: uuid, embedder: embedder, batchSize: 16)
        let spans = try await store.embeddedSpans(in: uuid, modelID: embedder.modelID, before: bookEnd)
        #expect(spans.contains { $0.spineIndex == 4 })
        #expect(!spans.contains { $0.spineIndex >= 5 })
    }

    @Test("round-3 guards: repeated third-person author mention, shifted Index->Notes, Snow Crash bonus excerpt, spelled-out omnibus, and front-copyright footnotes")
    func round3GuardsAndSafetyRules() {
        let spines = (0 ..< 14).map { "s\($0).xhtml" }
        let weights = [500.0, 12_000.0] + Array(repeating: 30_000.0, count: 10) + [12_000.0, 12_000.0]

        // 1) Third-person author mention requires repeated mentions (>= 3 name-token hits in prose),
        //    hiding classic third-party essays while preserving single-mention podcasts/quotes/datelines.
        let thirdParty = FrontMatterClassifier.classify(
            title: "Of Mice and Men",
            authors: ["John Steinbeck"],
            spineHrefs: spines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Introduction", href: "s1.xhtml"),
                .init(title: "Chapter 1", href: "s2.xhtml"),
                .init(title: "Afterword", href: "s13.xhtml"),
            ],
            spineWeights: weights,
            openingText: [
                1: "INTRODUCTION\nJohn Steinbeck celebrated friendship, both in his life and in his fiction. Steinbeck wrote letters daily, and Steinbeck's vision endured.",
                13: "Afterword\nJohn Steinbeck wrote this classic in 1937. Steinbeck lived in California, and Steinbeck revised it twice.",
            ],
        )
        #expect(thirdParty.front == [1])
        #expect(thirdParty.back == [13])

        // Single-mention author podcast/brand, quoted courtroom exchange, or long closing dateline stays visible.
        let singleMentionCases = [
            "Preface\nEvery day on The Dave Ramsey Show I talk with families trying to get out of debt.",
            "Afterword\n\"Yes or no, did you tell Dave Ramsey that the margin rules were broken?\" the prosecutor asked.",
            "Preface\nThis work grew out of years of research across six cities.\n— Dave Ramsey, Nashville, Tennessee, October 2024",
        ]
        for text in singleMentionCases {
            let res = FrontMatterClassifier.classify(
                title: "Money Guide",
                authors: ["Dave Ramsey"],
                spineHrefs: spines,
                navigation: [
                    .init(title: "Cover", href: "s0.xhtml"),
                    .init(title: "Preface", href: "s1.xhtml"),
                    .init(title: "Chapter 1", href: "s2.xhtml"),
                ],
                spineWeights: weights,
                openingText: [1: text],
            )
            #expect(res.front.isEmpty)
        }

        // Non-fiction Volume 2 preface saying "sequel" and subtitle "by" stay visible;
        // corroborated "Note on ... Edition" is hidden while "A Note on Chronology" stays visible.
        let nonFiction = FrontMatterClassifier.classify(
            title: "Capital and Ideology",
            authors: ["Thomas Piketty"],
            spineHrefs: spines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "A Note on Chronology", href: "s1.xhtml"),
                .init(title: "Note on the 50th Anniversary Edition", href: "s2.xhtml"),
                .init(title: "Introduction: Guided by Invisible Hands", href: "s3.xhtml"),
                .init(title: "Preface", href: "s4.xhtml"),
                .init(title: "Chapter 1", href: "s5.xhtml"),
            ],
            spineWeights: [500, 1_500, 10_000, 10_000, 10_000] + Array(repeating: 30_000.0, count: 9),
            openingText: [
                1: "A Note on Chronology\nEvents unfold concurrently across distant regions.",
                2: "Note on the 50th Anniversary Edition\nIn this edition, hundreds of emendations have been made.",
                3: "Introduction\nMarkets coordinate dispersed knowledge across millions of people.",
                4: "Preface\nThis book is in large part a sequel to my earlier study of inequality.",
            ],
        )
        #expect(nonFiction.front == [2]) // Only the corroborated anniversary edition note is hidden.

        // 2) Shifted TOC Index -> Notes (*Sapiens*), Snow Crash special-edition bonus excerpt,
        //    combined Acknowledgments+Notes spine, and exact "About the Book" vs "About the Book of Job".
        let backGuards = FrontMatterClassifier.classify(
            title: "Sapiens",
            authors: ["Yuval Noah Harari"],
            spineHrefs: spines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Chapter 1", href: "s1.xhtml"),
                .init(title: "Index", href: "s9.xhtml"),
                .init(title: "Excerpt from Lagos in Eridu", href: "s10.xhtml"),
                .init(title: "Acknowledgments", href: "s11.xhtml"),
                .init(title: "Notes", href: "s11.xhtml"),
            ],
            spineWeights: weights,
            openingText: [
                9: "Notes\nDue to limitations of space, this notes section includes selected references.",
                10: "Excerpt from Lagos in Eridu\nIncluded in this special edition are two bonus scenes.",
                12: "About the Book of Job\nJob lived in the land of Uz and endured great trials.",
                13: "About the Book\nJonas lives in an orderly community with no color or music.",
            ],
        )
        #expect(backGuards.back == [13]) // s9 Notes, s10 bonus scenes, s11 Ack+Notes, s12 Job all preserved!

        // 3) Box set with spelled-out chapter numbers ("One", "Two", "Three", "Four") after "Read On" aborts sweep,
        //    and front-copyright EPUBs stop sweeping at tiny untitled "* ..." pop-up footnotes.
        let omniSpines = (0 ..< 16).map { "s\($0).xhtml" }
        let omniWeights = [500.0] + Array(repeating: 25_000.0, count: 8) + [600.0, 500.0, 15_000.0, 15_000.0, 15_000.0, 15_000.0, 15_000.0]
        let omni = FrontMatterClassifier.classify(
            title: "Box Set",
            authors: ["Author"],
            spineHrefs: omniSpines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Chapter 1", href: "s1.xhtml"),
                .init(title: "Read On", href: "s9.xhtml"),
                .init(title: "Ash", href: "s10.xhtml"),
                .init(title: "One", href: "s11.xhtml"),
                .init(title: "Two", href: "s12.xhtml"),
                .init(title: "Three", href: "s13.xhtml"),
                .init(title: "Four", href: "s14.xhtml"),
            ],
            spineWeights: omniWeights,
        )
        #expect(omni.back == [9]) // Only the "Read On" card is hidden; Book 2 One..Four stay visible!

        let frontCopySpines = (0 ..< 14).map { "s\($0).xhtml" }
        let frontCopyWeights = [500.0] + Array(repeating: 30_000.0, count: 8) + [600.0, 12_000.0, 1_000.0, 700.0, 650.0]
        let frontCopy = FrontMatterClassifier.classify(
            title: "Annotated Novel",
            authors: ["Author"],
            spineHrefs: frontCopySpines,
            navigation: [
                .init(title: "Cover", href: "s0.xhtml"),
                .init(title: "Chapter 1", href: "s1.xhtml"),
                .init(title: "Excerpt: Next Book", href: "s9.xhtml"),
                .init(title: "Chapter 1", href: "s10.xhtml"),
                .init(title: "About the Author", href: "s11.xhtml"),
            ],
            spineWeights: frontCopyWeights,
            openingText: [
                12: "* Newspeak was the official language of Oceania.",
                13: "* Compound words such as speakwrite were common.",
            ],
        )
        #expect(frontCopy.back == [9, 10, 11]) // Trailing untitled footnotes s12..s13 preserved even without back Copyright!
    }
}
