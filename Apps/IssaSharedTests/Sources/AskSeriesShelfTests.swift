import Foundation
import IssaAsk
import IssaCore
import Testing

@testable import IssaReader_iOS

@Suite("Series Ask UI resolution and labels")
@MainActor
struct AskSeriesShelfTests {
    private func stubBook(uuid: String) -> Book {
        let json: [String: Any] = [
            "uuid": uuid, "title": "Book",
            "authors": [], "narrators": [], "creators": [], "collections": [], "identifiers": [],
            "tags": [], "series": [],
        ]
        return try! JSONDecoder().decode(Book.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("buttonTitle names range when contiguous and falls back to 'Ask series' on gaps or unreadable volumes")
    func buttonTitleAndCaption() {
        let url = URL(fileURLWithPath: "/tmp/dummy.epub")
        let contiguous = AskSeriesResolution(
            currentNumber: 4,
            usable: [
                .init(book: stubBook(uuid: "1"), number: 1, fileURL: url),
                .init(book: stubBook(uuid: "2"), number: 2, fileURL: url),
                .init(book: stubBook(uuid: "3"), number: 3, fileURL: url),
            ],
            missingNumbers: [],
        )
        #expect(contiguous.buttonTitle == "Ask Books 1–4")
        #expect(contiguous.scopeCaption == "Series searches Books 1–3 and sends excerpts from them alongside this book up to here.")

        let gapped = AskSeriesResolution(
            currentNumber: 4,
            usable: [
                .init(book: stubBook(uuid: "1"), number: 1, fileURL: url),
                .init(book: stubBook(uuid: "3"), number: 3, fileURL: url),
            ],
            missingNumbers: [2],
        )
        #expect(gapped.buttonTitle == "Ask series")
        #expect(gapped.scopeCaption == "Series searches Books 1, 3 and sends excerpts from them alongside this book up to here. Book 2 isn't downloaded.")

        let singleEarlier = AskSeriesResolution(
            currentNumber: 2,
            usable: [.init(book: stubBook(uuid: "1"), number: 1, fileURL: url)],
            missingNumbers: [],
        )
        #expect(singleEarlier.buttonTitle == "Ask Books 1–2")
        #expect(singleEarlier.scopeCaption == "Series searches Book 1 and sends excerpts from it alongside this book up to here.")

        let afterDrop = contiguous.dropping(failedNumbers: [2])
        #expect(afterDrop.buttonTitle == "Ask series")
        #expect(afterDrop.usable.map(\.number) == [1, 3])
        #expect(afterDrop.allMissingNumbers == [2])
        #expect(afterDrop.scopeCaption.contains("Book 2 couldn't be opened."))
    }

    @Test("downloadedTextURL falls back to downloaded .ebook when aligned .readaloud is not on device")
    func downloadedTextURLFindsEbookForReadalongBook() {
        let ebookURL = URL(fileURLWithPath: "/tmp/book-ebook.epub")
        let readaloudURL = URL(fileURLWithPath: "/tmp/book-readaloud.epub")
        let chosen = AskSeriesResolution.downloadedTextURL(
            isDownloaded: { $0 == .ebook },
            localURL: { $0 == .readaloud ? readaloudURL : ebookURL },
            fileExists: { $0 == ebookURL.path },
        )
        #expect(chosen == ebookURL)

        let preferredReadaloud = AskSeriesResolution.downloadedTextURL(
            isDownloaded: { $0 == .readaloud || $0 == .ebook },
            localURL: { $0 == .readaloud ? readaloudURL : ebookURL },
            fileExists: { _ in true },
        )
        #expect(preferredReadaloud == readaloudURL)
    }

    @Test("AskJob inherits seriesScope and scopeFooter across follow-ups and cancellation restore")
    func askJobPreservesSeriesMetadata() {
        let boundary = ReadingBoundary(spineIndex: 1, charOffset: 40)
        let job = AskJob(
            bookUUID: "b2", question: "Q1", boundary: boundary,
            answerer: .openAI,
        )
        job.scopeFooter = "Searched Book 1 and this book up to this point."
        job.state = .answered(AskAnswer(text: "A1", citations: [], notYetRevealed: false))

        let follow = AskJob(following: job, question: "Q2")
        #expect(follow.scopeFooter == job.scopeFooter)
        let restored = follow.restoringLastExchange()
        #expect(restored?.scopeFooter == job.scopeFooter)
    }

    private final class BundleMarker {}

    @Test("AskCoordinator ignores seriesScope on-device, enables it for providers, and resets scope/footer on cloud fallback")
    func coordinatorRespectsOnDeviceExclusionAndCloudFallback() async throws {
        let rig = try AskProviderTests.Rig()
        defer { rig.cleanUp() }
        let source = try AskCoordinatorTests.source()
        let boundary = AskCoordinatorTests.boundary()
        let earlierURL = try #require(
            Bundle(for: BundleMarker.self).url(forResource: "readalong", withExtension: "epub"),
        )
        let earlier = AskScope.Volume.earlier(
            source: try BookSource(bookUUID: "earlier-1", fileURL: earlierURL),
            bookNumber: 1,
        )
        let scope = AskScope(
            current: .init(source: source, boundary: boundary, bookNumber: 2),
            earlier: [earlier],
        )

        let deviceJob = try #require(rig.coordinator.ask(
            "What did Alice follow?", source: source, boundary: boundary,
            answerer: .device, seriesScope: scope,
        ))
        await deviceJob.task?.value
        #expect(deviceJob.seriesScope == nil)
        #expect(deviceJob.scopeFooter == boundary.footer)

        // With OpenAI provider, seriesScope IS active and reflected in scopeFooter.
        let scripted = ScriptedAnswerModel(
            turns: [.answer("Alice followed a white rabbit.\nSources: 1")],
            contextSize: 200_000,
            runsItsOwnToolLoop: true,
        )
        rig.providers[.openAI] = scripted
        rig.register(.openAI)
        let providerJob = try #require(rig.coordinator.ask(
            "What did Alice follow?", source: source, boundary: boundary,
            answerer: .openAI, seriesScope: scope,
        ))
        await providerJob.task?.value
        #expect(providerJob.seriesScope != nil)
        #expect(providerJob.scopeFooter.contains("Book 1"))

        // Cloud → device fallback when cloud throws `.cloudUnreachable` MUST clear
        // `seriesScope` and reset `scopeFooter` back to single-book wording!
        let fallbackRig = try AskAnswererTests.rig(
            cloud: [ScriptedAnswerModel.Turn(failure: AskFailure.cloudUnreachable)],
        )
        defer { fallbackRig.cleanUp() }
        let cloudFallbackJob = try #require(fallbackRig.coordinator.ask(
            "What did Alice follow?", source: source, boundary: boundary,
            answerer: .cloud, seriesScope: scope,
        ))
        await cloudFallbackJob.task?.value
        #expect(cloudFallbackJob.fellBackToDevice)
        #expect(cloudFallbackJob.seriesScope == nil)
        #expect(cloudFallbackJob.scopeFooter == boundary.footer)
    }
}
