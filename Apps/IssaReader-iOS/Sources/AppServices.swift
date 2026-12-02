import CoreSpotlight
import IssaCore
import IssaPlayback
import IssaUI
import Observation
import UIKit
import UserNotifications

/// The app's long-lived objects, and the one place it is started from.
///
/// CarPlay connects to a scene of its own, and can do so while the phone app has
/// never been foregrounded — no window, no `RootView`, and therefore, until now,
/// no restored session, no library, and a `CarPlayBridge.onPlay` that was still
/// nil. The car found an empty list and rows that did nothing. Hanging the
/// bootstrap off the app delegate instead of a view means the car finds a
/// working app.
///
/// `start()` is idempotent and called from both places: the delegate, which runs
/// however the app was launched, and the scene, which covers the case where the
/// delegate has not been reached yet.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let app: AppModel
    let settings = PlaybackSettings()
    let nowPlaying = NowPlayingController()
    /// Above the reader, because `AppModel.readerDidClose` evicts the
    /// `ReaderModel` the moment its screen goes away and an answer has to
    /// outlive that — including all the way into the background.
    let ask: AskCoordinator
    /// The books the reader added from their own files, for the whole process
    /// like `ask`: every window's list and reader, and an account's exit, use
    /// this one.
    let local = LocalLibrary()

    /// Held because `UNUserNotificationCenter` keeps its delegate weakly, and a
    /// delegate nobody owns is a notification tap that does nothing.
    private var askNotifications: AskNotificationDelegate?

    private var started = false

    private init() {
        #if ISSA_UITEST_FIXTURE
        // Before `AppModel` exists rather than in a property initialiser: it
        // reads `issa.lastServer` in its own init, and the stub has to be
        // registered before any request can be made. Not compiled on Release at
        // all — `EXCLUDED_SOURCE_FILE_NAMES` drops the files; see
        // `UITestFixture` for what each gate is actually worth.
        if let fixture = UITestFixture.installIfRequested() {
            app = AppModel(keychain: fixture.tokens)
            UITestFixture.configure(app)
        } else {
            app = AppModel()
        }
        ask = AskProviderFixture.coordinatorIfRequested() ?? AskCoordinator()
        if ProcessInfo.processInfo.arguments.contains("-IssaUITestFixture") {
            AskProviderFixture.resetSettings(settings)
        }
        #else
        app = AppModel()
        ask = AskCoordinator()
        #endif
    }

    func start() {
        guard !started else { return }
        started = true

        // Package-bundled fonts are not registered automatically the way an
        // app's UIAppFonts entry would be, so this must run before first render.
        IssaFonts.register()
        // Faces the reader imported in an earlier session. Registration is
        // per-process, so without this a book set in an imported face renders
        // in the fallback and the setting looks forgotten.
        if let fonts = CustomFonts.importedDirectory { CustomFonts.registerAll(in: fonts) }
        // Early builds put downloads in Caches, which iOS purges.
        BookContentService.migrateFromCachesIfNeeded()

        // A session boundary, and the build a report came from. Without it a
        // six-hour export runs several launches together with no way to tell
        // where one ended, and no way to know which build produced it.
        let info = Bundle.main.infoDictionary
        IssaLog.info("app launched", [
            "version": info?["CFBundleShortVersionString"] as? String ?? "?",
            "build": info?["CFBundleVersion"] as? String ?? "?",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
        ])

        nowPlaying.configure(settings: settings)
        // Playback starts and stops from places with no view to thread this
        // through: a CarPlay list item, the reader closing, one kind of book
        // displacing the other.
        app.nowPlayingController = nowPlaying
        // Deleting a download has to take that book's question index with it.
        app.ask = ask
        ask.setSkipParatext(settings.askSkipParatext)
        // Set at launch rather than when the first question is asked: a
        // notification tapped from a cold launch arrives before any sheet has
        // ever been opened, and a delegate set later would miss it.
        let delegate = AskNotificationDelegate(coordinator: ask, app: app, local: local)
        askNotifications = delegate
        UNUserNotificationCenter.current().delegate = delegate
        connectLocalBooks()
        connectCarPlay()
        app.startRestore()
    }

    /// Hands the local library to the objects that keep state per book: an
    /// account's exit keeps these books' (`AppModel.localBookUUIDs`), a book
    /// leaving the list lets its reader go at once, and one that is gone for
    /// good takes its question index, reader style and level with it.
    private func connectLocalBooks() {
        LocalBooksWiring.connect(app: app, local: local, ask: ask, settings: settings) { local in
            #if ISSA_UITEST_FIXTURE
            LocalImportFixture.importIfRequested(into: local)
            #endif
        }
    }

    /// Hands CarPlay the things it cannot reach on its own: the library,
    /// somewhere to start a book, chapters, covers, and which surface the
    /// controls belong to.
    private func connectCarPlay() {
        let bridge = CarPlayBridge.shared
        bridge.update(books: app.books, downloaded: app.downloadedUUIDs)
        // That first update ran before the async restore has produced any
        // books. The later ones cannot live in a view's `.onChange`: when the
        // car is what launched the app there is no window scene, no `RootView`
        // body ever evaluates, and the shelves would stay on their empty state
        // for the whole drive — the exact lifecycle this file exists for.
        observeLibraryForCarPlay()

        bridge.onPlay = { [app, settings, nowPlaying] bookID in
            guard let book = app.books.first(where: { $0.uuid == bookID }) else {
                return "That book is no longer in your library."
            }
            await app.startListening(to: book, nowPlaying: nowPlaying, settings: settings)
            // Reported back rather than logged: streaming needs a signal, a car
            // often has none, and a row that silently does nothing at 70mph is
            // indistinguishable from a crash.
            return app.listeningError
        }

        bridge.onCycleRate = { [settings, nowPlaying] in
            // Through the rates a driver actually wants, wrapping around: there
            // is no keyboard in a car and no menu on the Now Playing template.
            let rates: [Double] = [1.0, 1.25, 1.5, 1.75, 2.0]
            let current = settings.playbackRate
            let next = rates.first { $0 > current + 0.01 } ?? rates[0]
            settings.playbackRate = next
            nowPlaying.coordinator?.player.rate = Float(next)
            nowPlaying.publish()
        }

        // `observeSurface`, not a bare assignment: it hands the listener the
        // surface the bridge is already on, so this is right even for a car
        // that connected before this line ran. See `CarPlayBridge.surface` for
        // why the ordering is not ours to rely on.
        bridge.observeSurface { [app, nowPlaying] surface in
            nowPlaying.setSurface(surface)
            // The model needs it too, and for a different reason: Now Playing
            // uses the surface to pick a command map, while `AppModel` uses it
            // to decide whether a book playing through the car may be handed
            // back to the reader on the phone. Doing that mid-drive would take
            // the book off the dashboard.
            app.setControlSurface(surface)
        }

        bridge.playingBookUUID = { [app] in app.playbackBook?.uuid }

        // Chapters come from whichever is actually playing. `app.listening` is
        // what CarPlay itself starts — `startListening` builds an
        // AudiobookCoordinator even for a book whose audio is a read-along —
        // but narration started from the reader on the phone before or during
        // a drive plays through `app.reader`'s ReadalongCoordinator instead,
        // and that book has no tracks at all, only a table of contents. The
        // list used to be hardcoded to the audiobook path alone, so it went
        // silently empty — and Up Next silently did nothing when tapped — the
        // moment a book was already narrating that way. `playingBookUUID`
        // just above already had to make this same distinction.
        bridge.chapters = { [app] in
            // The coordinator's chapters, not its tracks. For the server's own
            // manifest the two are the same list; for a read-along played from
            // its own narration chunks the tracks are a hundred and seventy-six
            // files cut by silence, and Up Next would have offered a car a
            // scrolling list of them under no name anybody wrote.
            if let coordinator = app.listening { return coordinator.chapters.map(\.title) }
            guard let reader = app.reader, let package = reader.package else { return [] }
            return CarPlayChapters.entries(for: package).map(\.title)
        }
        bridge.currentChapter = { [app] in
            if let coordinator = app.listening { return coordinator.chapterIndex }
            guard let reader = app.reader, let package = reader.package else { return nil }
            // By the page's place in its file, not the file alone: several
            // chapters can share one, and each has its own row.
            let layout = reader.layout
            return CarPlayChapters.currentIndex(
                in: CarPlayChapters.entries(for: package), spineIndex: reader.chapterIndex,
                offset: reader.currentPage?.characterRange.location ?? 0,
            ) { layout?.fragmentRange(for: $0)?.location }
        }
        bridge.onPlayChapter = { [app] index in
            if let coordinator = app.listening {
                await coordinator.play(chapter: index)
                return
            }
            guard let reader = app.reader, let package = reader.package else { return }
            let entries = CarPlayChapters.entries(for: package)
            guard entries.indices.contains(index) else { return }
            await reader.go(toChapter: entries[index].spineIndex, fragment: entries[index].fragment)
            // The car asked to *play* the chapter. Turning the page alone left
            // the voice in the old chapter, and the jump was then saved as the
            // listener's chosen place — pinning the synced position there
            // while every write the narration made was refused as a step back.
            await reader.playFirstSentenceOnPage()
        }

        bridge.cover = { [app] bookUUID in
            guard let session = app.session else { return nil }
            let service = LibraryService(client: session.client)
            // Square, and small: this is a list row in a car, not the Lock
            // Screen tile.
            //
            // By the book wherever the catalogue has it, so a 3.x server is
            // asked for the art by content hash rather than through its
            // redirecting uuid route. The uuid route is kept for a row the
            // catalogue no longer holds — the car's list can outlive a refresh
            // that dropped the book — because a missing book is no reason to
            // show a car no art at all.
            guard let book = app.bookByUUID[bookUUID] else {
                return try? await service.coverData(for: bookUUID, shape: .square, pixelWidth: 240)
            }
            return try? await service.coverData(for: book, shape: .square, pixelWidth: 240)
        }
    }

    /// Mirrors the library into the CarPlay bridge for as long as the process
    /// lives, re-arming itself after each change the way `withObservationTracking`
    /// requires. Observation rather than a SwiftUI `.onChange` because the
    /// bridge must hear about the restore finishing even when no view exists.
    private func observeLibraryForCarPlay() {
        withObservationTracking {
            _ = app.books
            _ = app.downloadedUUIDs
        } onChange: { [weak self] in
            // `onChange` fires on willSet and off the main actor; the hop is
            // also what defers the read until the new values have landed.
            // Weak here as well as on the task: a strong outer capture would
            // make the inner one a formality.
            Task { @MainActor [weak self] in
                guard let self else { return }
                CarPlayBridge.shared.update(books: app.books, downloaded: app.downloadedUUIDs)
                observeLibraryForCarPlay()
            }
        }
    }
}

/// Exists only so the app is started by the process rather than by a window.
///
/// See `AppServices`. A SwiftUI app needs no delegate of its own — the CarPlay
/// scene is declared in the Info.plist and instantiated straight from it — but
/// without one there is no hook that runs when the *car* is what launched the
/// app.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil,
    ) -> Bool {
        MainActor.assumeIsolated { AppServices.shared.start() }
        return true
    }
}
