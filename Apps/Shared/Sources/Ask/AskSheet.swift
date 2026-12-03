#if !os(tvOS)
import IssaAsk
import IssaUI
import SwiftUI

/// One question, one answer, nothing kept.
///
/// Four states in one view rather than four screens, because they are one
/// thought: the reader asks, waits, reads, and either asks again or closes. A
/// navigation stack between them would put a Back button on a conversation that
/// has nowhere to go back to.
///
/// Done always dismisses, and a working job carries on behind it — which is the
/// point of the whole job model, and the reason the footer says so in words.
struct AskSheet: View {
    /// What is holding this view, and therefore whether it may take all the
    /// height it is offered.
    ///
    /// A sheet's height is the sheet's business — the detents decide it, and the
    /// stack fills whatever they settle on so the composer stays at the top
    /// rather than floating in the middle. A panel's height is the *content's*
    /// business: a popover is sized by what is inside it, so a stack that always
    /// claims the full height reports a height that means nothing, and the
    /// scroller wrapped around it never learns there is anything to scroll.
    enum Layout {
        case sheet
        case panel

        /// Whether the stack grows to fill the height on offer rather than
        /// reporting its own.
        var fillsOfferedHeight: Bool { self == .sheet }
    }

    let model: ReaderModel
    var layout: Layout = .sheet
    @Environment(AskCoordinator.self) private var coordinator
    @Environment(PlaybackSettings.self) private var settings
    @Environment(AppModel.self) private var app: AppModel?
    @Environment(LocalLibrary.self) private var local: LocalLibrary?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var question = ""
    @State private var followUp = ""
    @State private var chips: [String] = AskSuggestions.chips(topNames: [])
    @State private var seriesResolution: AskSeriesResolution = .empty
    @State private var seriesVolumes: [AskScope.Volume] = []
    @State private var seriesLoadTask: Task<Void, Never>?
    @State private var availability = AskAvailability.current()
    /// Whether "Use Apple's servers" is offered, and whether it can be used.
    @State private var cloud: CloudAvailability = .unavailable(reason: "not read yet")
    /// Where this question goes. Starts at the Settings default for every new
    /// question, so choosing Apple's servers or a provider once never quietly
    /// sends the next one there too.
    @State private var choice: AskAnswerer = .device
    /// Whether the servers' availability has been read since the sheet opened.
    /// The question's starting choice is set from it once; the task that
    /// reads it runs again when the book finishes opening, and resetting the
    /// choice then overwrote a switch the reader had just turned — sending a
    /// question they had kept on the device to Apple's servers.
    @State private var cloudRead = false
    /// Whether the last Send arrived before the book had finished laying out.
    ///
    /// A flag rather than a computed check on the reader, because the two things
    /// it would have to ask — `askSource()` and `readingBoundary()` — build a
    /// `BookSource` and read the layout, and doing that on every render pass is
    /// the mistake `showsAskPill` was making a few files away.
    @State private var isStillOpening = false
    /// Whether the Ask AI page is open over the sheet, from the menu's "Ask AI
    /// Settings…" or the set-up prompt's Set Up.
    @State private var showsSettings = false
    @FocusState private var fieldFocused: Bool
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    @FocusState private var followUpFocused: Bool

    /// Reported upwards so the presenting sheet can grow from medium to large
    /// when an answer needs the room. Measured rather than guessed: a two-line
    /// answer in a half sheet and a nine-line one in the same half sheet are
    /// different failures.
    var onContentHeight: ((CGFloat) -> Void)?

    private var job: AskJob? { coordinator.job(for: model.book.uuid) }

    /// The reader's own providers. Empty for nearly everyone, and then the
    /// sheet is exactly what it was: no picker until a key is registered.
    private var providers: [ProviderKind] { coordinator.keys.registered }

    /// Whether anything here can answer: the device, or a reader's own
    /// provider — which brings Ask to a device that cannot run Apple
    /// Intelligence.
    private var canAsk: Bool {
        coordinator.canAsk(deviceReady: availability.isReady, providersOff: settings.askProvidersOff)
    }

    /// The places this question could go, for the picker: those that are on.
    private var choices: [AskAnswerer] {
        AskDefaults.offered(
            settings: settings, registered: providers, deviceSupported: AskDefaults.supported(availability),
            cloudOffered: availability.isReady && cloud.offersSwitch,
        )
    }

    /// Where a new question starts.
    private var defaultChoice: AskAnswerer? {
        AskDefaults.defaultAnswerer(stored: settings.askDefaultAnswerer, offered: choices, registered: coordinator.keys.registered)
    }

    /// The model the pill names, for a question going to a reader's provider.
    private var pillModel: String? {
        if let name = job?.providerModelName { return name }
        guard let kind = choice.provider else { return nil }
        return coordinator.keys.registration(for: kind)?.model.displayName
    }

    /// What the pill at the foot of the sheet has to say, when it has anything.
    ///
    /// Nil for an "Apple Intelligence is off" sentence and for a failure, which
    /// have nothing to disclose either way, and nil for `.withheld` — an
    /// answered state with nothing behind it: the "not yet" sentinel is a
    /// constant in this repo, and the pill under it used to say a machine had
    /// written it.
    ///
    /// Not nil for the composer, which is the change. The reader deciding
    /// whether to type is the one who most needs to know the answer will be
    /// worked out here, and the pill said nothing at all until an answer
    /// existed. The working state gets the same wording rather than none, so a
    /// pill does not blink out for the twenty seconds a generation takes.
    private var originState: AskOriginState? {
        guard canAsk else { return nil }
        switch job?.state {
        case .none:
            // While the reader types, the band under "Answer with" says where
            // the question will go and what it sends; a pill saying it again
            // at the foot of the sheet was the same fact twice.
            return nil
        case .working:
            return .unanswered(job?.answeredBy ?? .device)
        case let .answered(answer):
            return answer.origin == .withheld ? nil : .answered(answer.origin, job?.answeredBy ?? .device)
        case .failed:
            return nil
        }
    }

    /// The question's starting choice: the reader's default, where the servers
    /// can take a question at all.
    private func resetAnswerer() {
        choice = defaultChoice ?? .device
        if choice == .cloud { coordinator.prepareCloud() }
    }

    var body: some View {
        Group {
            if layout.fillsOfferedHeight {
                // Scrolls when it has to. At the largest accessibility sizes,
                // with the keyboard up, the header, the field, the picker and
                // its caption are taller than a sheet, and a stack that cannot
                // scroll pushed the title and Done off the top (1.8.0's sweep).
                // At least the height on offer, so the pill still sits at the
                // foot when everything fits.
                GeometryReader { proxy in
                    ScrollView {
                        stack.frame(minHeight: proxy.size.height, alignment: .topLeading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                stack
            }
        }
        .background(Palette.paper)
        .sheet(isPresented: $showsSettings) { settingsSheet }
        // Keyed on whether the book has finished opening. The sparkle opens
        // this sheet while the book is still laying out, when there is no file
        // to warm up from, and a bare `.task` ran once, found nothing, and was
        // never run again: no warm-up for that book at all, so the reader's
        // question built the index itself — and a warm-up started by the next
        // opening raced it over the same file.
        .task(id: model.package != nil) {
            // Availability can have changed since the app launched — the reader
            // may have been to Settings and turned Apple Intelligence on — and
            // this is the moment the copy has to be right.
            coordinator.keys.refresh()
            availability = coordinator.deviceAvailability()
            cloud = coordinator.cloudAvailability()
            if job == nil, !cloudRead { resetAnswerer() }
            cloudRead = true
            // Before the availability guard: a notification was delivered while
            // Apple Intelligence was on, and turning it off afterwards must not
            // leave the banner about it sitting on the lock screen for ever.
            coordinator.reopened(bookUUID: model.book.uuid)
            // The index is built and the chips found wherever something can
            // answer. Nothing in this is a request to a provider: the device's
            // model is warmed only where it is ready (`AskCoordinator.prepare`).
            guard canAsk else { return }
            coordinator.prepare(for: model)
            refreshSeries()
            chips = await coordinator.suggestions(for: model)
        }
        .onDisappear {
            seriesLoadTask?.cancel()
            seriesLoadTask = nil
        }
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: Metrics.spacing16) {
            header
            content
            // Pushed to the foot of the sheet, and outside the answer's own
            // `VStack`: that one is measured to decide between the medium and
            // large detents, and a pill that grew the measurement would open
            // sheets full-height to make room for a caption.
            if let originState {
                Spacer(minLength: 0)
                AskOriginPill(state: originState, providerModel: pillModel)
            } else if showsSetupNudge {
                Spacer(minLength: 0)
                setupNudge
            }
        }
        .padding(Metrics.spacing24)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - Chrome

    private var header: some View {
        HStack(spacing: Metrics.spacing8) {
            Text("Ask about this book")
                .font(Typography.headline)
                .foregroundStyle(Palette.ink)
            BetaPill()
            Spacer()
            Button("Done") { dismiss() }
                .font(Typography.callout.weight(.semibold))
                .foregroundStyle(Palette.tangerine)
        }
    }

    @ViewBuilder
    private var content: some View {
        if !canAsk {
            unavailable
        } else if let job {
            switch job.state {
            case .working: working(job)
            case let .answered(answer):
                // An answer with no prose in it is a failure that got this far.
                // The engine refuses those now, so this is the last line of
                // defence — and it is the line that would have turned 1.2.0
                // (41)'s blank card into a sentence the reader could act on.
                if answer.text.isEmpty {
                    failed(job, .other(AskFailure.couldNotAnswer))
                } else {
                    answered(job, answer)
                }
            case let .failed(failure): failed(job, failure)
            }
        } else {
            compose
        }
    }

    // MARK: - Compose

    private var compose: some View {
        VStack(alignment: .leading, spacing: Metrics.spacing16) {
            TextField("Ask about the story so far…", text: $question)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .foregroundStyle(Palette.ink)
                .submitLabel(.go)
                .focused($fieldFocused)
                .onSubmit { send(includeSeries: false) }
                .padding(Metrics.spacing12)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Metrics.radiusMedium))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.radiusMedium)
                        .strokeBorder(Palette.border, lineWidth: 1)
                }
                .accessibilityIdentifier("ask.field")

            if showsSeriesSendButtons {
                seriesSendButtons
            }

            answerer

            // Six, wrapped. Two of them were two spellings of the same idea —
            // "Who is X?" and the recap — and a reader who wanted to know what
            // the feature could do learned that it did those two things.
            //
            // `FlowRow` rather than an `HStack` that clips or a scroller: the
            // chips are different lengths, a fixed row leaves the last one half
            // off the screen, and `AskSourcesRow` explains why a horizontal
            // scroller inside a sheet detent is a gesture fight. It is the same
            // layout the book details screen wraps its tags with.
            FlowRow(spacing: Metrics.spacing8) {
                ForEach(chips, id: \.self) { chip in
                    Button {
                        question = chip
                        send(includeSeries: false)
                    } label: {
                        Text(chip)
                            .font(Typography.footnote)
                            .foregroundStyle(Palette.inkSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, Metrics.spacing12)
                            .padding(.vertical, Metrics.spacing8)
                            .background(Palette.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(Palette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            // The chips take the same path as the field, so they need the same
            // answer: tapping one before the book is laid out used to do
            // nothing at all.
            if isStillOpening {
                Text("Still opening this book. Try again in a moment.")
                    .font(Typography.footnote)
                    .foregroundStyle(Palette.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ask.stillOpening")
            }
        }
        // Focused on appear, not on the sheet's: the reader opened this to type.
        // And every new question starts at the reader's default.
        .onAppear {
            fieldFocused = true
            resetAnswerer()
        }
    }

    /// Where this question goes, and what it sends.
    ///
    /// A menu of every place that is on whenever there is more than one — the
    /// default first, then the rest, then the way to Ask AI's settings — and
    /// under it, always, the band that says what leaves the device and to
    /// whom: the same band Settings draws on each place's card. A menu rather
    /// than a segmented control, because four places do not fit a phone's
    /// width at the larger text sizes, and never a menu of one (`ios27` pill).
    private var answerer: some View {
        VStack(alignment: .leading, spacing: Metrics.spacing12) {
            if choices.count > 1 {
                HStack(spacing: Metrics.spacing8) {
                    Text(AskAICopy.sheetAnswerWith)
                        .font(Typography.callout)
                        .foregroundStyle(Palette.ink)
                    Spacer(minLength: Metrics.spacing8)
                    answererMenu
                }
            }
            AskDisclosureBand(disclosure: captionDisclosure)
                .accessibilityIdentifier("ask.answerer.caption")
        }
        .onChange(of: choice) { _, now in
            if now == .cloud { coordinator.prepareCloud() }
        }
        // A place switched off while the sheet is open — from another window
        // on the Mac or the iPad — is no longer where this question goes, and
        // the band must not keep naming it: back to the default.
        .onChange(of: choices) { _, now in
            if !now.contains(choice) { resetAnswerer() }
            refreshSeries()
        }
    }

    private var answererMenu: some View {
        Menu {
            ForEach(AskDefaults.defaultFirst(choices, default: defaultChoice), id: \.self) { place in
                Toggle(isOn: Binding(get: { choice == place }, set: { if $0 { choice = place } })) {
                    Text(AskDefaults.choiceTitle(place, model: modelName(place)))
                    if place == defaultChoice { Text(AskAICopy.sheetMenuDefault) }
                }
                .accessibilityIdentifier("ask.answerer.\(AskDefaults.settingsValue(place))")
            }
            Divider()
            Button { openAskSettings() } label: {
                Label(AskAICopy.sheetMenuSettings, systemImage: "gearshape")
            }
            .accessibilityIdentifier("ask.answerer.settings")
        } label: {
            HStack(spacing: 4) {
                Text(AskDefaults.choiceTitle(choice))
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(Typography.callout)
            .foregroundStyle(Palette.tangerineText.color)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(AskAICopy.sheetAnswerWith)
        .accessibilityValue(AskDefaults.choiceTitle(choice))
        .accessibilityIdentifier("ask.answerer")
    }

    private func modelName(_ place: AskAnswerer) -> String? {
        place.provider.flatMap { coordinator.keys.registration(for: $0)?.model.displayName }
    }

    /// The band under the menu. The device chosen while it cannot answer yet
    /// — Apple Intelligence off or downloading — says why, and Apple's
    /// servers with the day's allowance spent say when it comes back, rather
    /// than the question going somewhere the reader did not pick.
    private var captionDisclosure: AskDisclosure {
        if choice == .device, !availability.isReady {
            return .warning(Self.unavailableSentence(for: availability))
        }
        if choice == .cloud, let limit = Self.cloudLimitSentence(for: cloud) {
            return .warning(limit)
        }
        return .caption(for: choice, authMethod: choiceAuthMethod)
    }

    private var choiceAuthMethod: AIKeys.AuthMethod {
        choice.provider.flatMap { coordinator.keys.registration(for: $0)?.authMethod } ?? .apiKey
    }

    /// Apple's servers with today's allowance spent: when it comes back.
    /// Static and pure so a test can hold it to saying so.
    static func cloudLimitSentence(for cloud: CloudAvailability) -> String? {
        guard case let .limitReached(resetDate) = cloud else { return nil }
        return AskFailure.cloudLimitReached(resetDate: resetDate).message(deviceNoun: AskDevice.noun)
    }

    // MARK: - Set-up prompt

    /// Shown while composing to a reader with no account of their own, until
    /// they close it: the one place outside Settings that says an account
    /// can answer instead.
    private var showsSetupNudge: Bool {
        job == nil && canAsk && providers.isEmpty && !settings.askSetupNudgeDismissed
    }

    private var setupNudge: some View {
        // Side by side, as the design draws it; stacked at the accessibility
        // text sizes, where a sentence, a button and a close button in one
        // row leave the sentence a word per line.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Metrics.spacing12))
            : AnyLayout(HStackLayout(spacing: Metrics.spacing12))
        return layout {
            HStack(spacing: Metrics.spacing12) {
                AskIconCircle(symbol: "sparkle", tone: Palette.Band.provider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AskAICopy.nudgeTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.ink)
                    Text(AskAICopy.nudgeBody)
                        .font(.footnote)
                        .foregroundStyle(Palette.inkSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: Metrics.spacing12) {
                Button(AskAICopy.nudgeSetUp) { openAskSettings() }
                    .buttonStyle(AskPrimaryButtonStyle(fullWidth: false))
                    .accessibilityIdentifier("ask.nudge.setUp")
                Button {
                    settings.askSetupNudgeDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.inkSecondary)
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AskAICopy.nudgeClose)
                .accessibilityIdentifier("ask.nudge.close")
            }
        }
        .padding(Metrics.spacing16)
        .background(Palette.Band.provider.fill.color, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ask.nudge")
    }

    // MARK: - Ask AI settings from the sheet

    /// The Ask AI page, over the reader on the phone and the iPad, and the
    /// Settings window's own tab on the Mac.
    private func openAskSettings() {
        #if os(macOS)
        UserDefaults.standard.set(SettingsWindowTab.askAI.rawValue, forKey: SettingsWindowTab.storageKey)
        openSettings()
        #else
        showsSettings = true
        #endif
    }

    private var settingsSheet: some View {
        NavigationStack {
            AskAISettingsPage()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showsSettings = false }
                            .accessibilityIdentifier("ask.settings.done")
                    }
                }
        }
        .tint(Palette.tangerineText.color)
        // Back to this question, with whatever the reader changed: a place
        // turned off is no longer where it goes, and a newly added provider or
        // cloud toggle unlocks series warm-up immediately.
        .onDisappear {
            coordinator.keys.refresh()
            availability = coordinator.deviceAvailability()
            cloud = coordinator.cloudAvailability()
            if !choices.contains(choice) { resetAnswerer() }
            if canAsk {
                coordinator.prepare(for: model)
                refreshSeries()
            }
        }
    }

    /// Resolves earlier downloaded whole-number books in the series, opens
    /// their EPUB headers off the main actor, and starts sequential index
    /// warm-up only when a cloud or user provider is offered (device-only
    /// readers pay zero EPUB I/O).
    private func refreshSeries() {
        seriesLoadTask?.cancel()
        guard choices.contains(where: { $0 != .device }) else {
            seriesResolution = .empty
            seriesVolumes = []
            seriesLoadTask = nil
            return
        }
        let resolved = AskSeriesResolution.resolve(for: model.book, app: app, local: local)
        guard !resolved.isEmpty else {
            seriesResolution = .empty
            seriesVolumes = []
            seriesLoadTask = nil
            return
        }
        seriesLoadTask = Task {
            let opened = await Task.detached(priority: .utility) {
                resolved.openVolumes()
            }.value
            guard !Task.isCancelled else { return }
            seriesVolumes = opened.volumes
            seriesResolution = resolved.dropping(failedNumbers: opened.failedNumbers)
            if !opened.volumes.isEmpty {
                coordinator.prepareEarlierVolumes(opened.volumes.map(\.source))
            }
        }
    }

    /// Side-by-side send buttons appear whenever earlier whole-number books of
    /// the current series are open on the device and a cloud or user provider
    /// is selected (the on-device model stays single-book).
    private var showsSeriesSendButtons: Bool {
        !seriesVolumes.isEmpty && !seriesResolution.isEmpty && choice != .device
    }

    private var canSubmitQuestion: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var seriesSendButtons: some View {
        VStack(alignment: .leading, spacing: Metrics.spacing8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Metrics.spacing8) {
                    singleBookSendButton(fillsWidth: false)
                    seriesSendButton(fixedHorizontal: true)
                }
                VStack(spacing: Metrics.spacing8) {
                    singleBookSendButton(fillsWidth: true)
                    seriesSendButton(fixedHorizontal: false)
                }
            }

            Text(seriesResolution.scopeCaption)
                .font(Typography.footnote)
                .foregroundStyle(Palette.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ask.seriesCaption")
        }
    }

    private func singleBookSendButton(fillsWidth: Bool) -> some View {
        Button {
            send(includeSeries: false)
        } label: {
            Text("Ask")
                .font(Typography.callout.weight(.semibold))
                .foregroundStyle(Palette.ink)
                .opacity(canSubmitQuestion ? 1 : 0.45)
                .lineLimit(fillsWidth ? 2 : 1)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: !fillsWidth, vertical: false)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .padding(.horizontal, fillsWidth ? Metrics.spacing12 : Metrics.spacing16)
                .padding(.vertical, 10)
                .background(
                    Palette.surface,
                    in: RoundedRectangle(cornerRadius: Metrics.radiusMedium, style: .continuous),
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.radiusMedium, style: .continuous)
                        .strokeBorder(Palette.borderStrong, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(!canSubmitQuestion)
        .accessibilityIdentifier("ask.send")
    }

    private func seriesSendButton(fixedHorizontal: Bool) -> some View {
        Button {
            send(includeSeries: true)
        } label: {
            Text(seriesResolution.buttonTitle)
                .font(Typography.callout.weight(.semibold))
                .foregroundStyle(.white)
                .opacity(canSubmitQuestion ? 1 : 0.7)
                .lineLimit(fixedHorizontal ? 1 : 2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: fixedHorizontal, vertical: false)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Metrics.spacing12)
                .padding(.vertical, 10)
                .background(
                    Palette.tangerineButton.color.opacity(canSubmitQuestion ? 1 : 0.35),
                    in: RoundedRectangle(cornerRadius: Metrics.radiusMedium, style: .continuous),
                )
        }
        .buttonStyle(.plain)
        .disabled(!canSubmitQuestion)
        .accessibilityIdentifier("ask.sendSeries")
    }

    /// Sends the question, or says why it could not be sent.
    ///
    /// `ask` returns nil whenever the reader's position or the book's file is
    /// not available yet, and both are missing for the second or two a book
    /// takes to lay out — which is exactly when a reader who tapped the sparkle
    /// on the way in is typing. The `@discardableResult` was discarded: the
    /// field was wiped, the keyboard went down, and nothing whatever happened,
    /// with no message. The question is kept and the keyboard with it, because
    /// the fix for this is to tap Send again a moment later.
    private func send(includeSeries: Bool = false) {
        let asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty else { return }
        // What the reader chose, if it can still take a question.
        let answerer: AskAnswerer = choices.contains(choice) ? choice : (choices.first ?? .device)
        // The device, chosen while it cannot answer yet: the caption already
        // says why, and the question stays in the field.
        if answerer == .device, !availability.isReady { return }
        let scope: AskScope?
        if includeSeries, answerer != .device, !seriesVolumes.isEmpty,
           let source = model.askSource(), let boundary = model.readingBoundary() {
            scope = AskScope(
                current: AskScope.Volume(
                    source: source, boundary: boundary,
                    bookNumber: seriesResolution.currentNumber,
                ),
                earlier: seriesVolumes,
                missingNumbers: seriesResolution.allMissingNumbers,
            )
        } else {
            scope = nil
        }
        guard coordinator.ask(asked, in: model, answerer: answerer, seriesScope: scope) != nil else {
            isStillOpening = true
            return
        }
        isStillOpening = false
        fieldFocused = false
        question = ""
    }

    // MARK: - Working

    private func working(_ job: AskJob) -> some View {
        VStack(alignment: .leading, spacing: Metrics.spacing16) {
            earlierExchanges(job.earlier, scope: job.seriesScope)

            askedQuestion(job.question)

            if let line = job.phaseLine {
                Text(line)
                    .font(Typography.footnote)
                    .foregroundStyle(Palette.inkTertiary)
            }

            if job.partial.isEmpty {
                PlaceholderBars()
            } else {
                Text(job.partial)
                    .font(Typography.body)
                    .foregroundStyle(Palette.ink)
                    .textSelection(.enabled)
            }

            HStack(spacing: Metrics.spacing16) {
                Button("Cancel") { coordinator.cancel(bookUUID: model.book.uuid) }
                    .font(Typography.callout)
                    .foregroundStyle(Palette.inkSecondary)
                Spacer()
            }

            Text("You can close this; you'll be told when the answer is ready.")
                .font(Typography.footnote)
                .foregroundStyle(Palette.inkTertiary)
        }
    }

    // MARK: - Answer

    private func answered(_ job: AskJob, _ answer: AskAnswer) -> some View {
        VStack(alignment: .leading, spacing: Metrics.spacing16) {
            earlierExchanges(job.earlier, scope: job.seriesScope)

            askedQuestion(job.question)

            Text(answer.text)
                .font(Typography.body)
                .foregroundStyle(Palette.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ask.answer")

            // Inside this stack on purpose — see `AskSourcesRow`. It is part of
            // the answer, so the height an opened excerpt adds is height the
            // sheet should grow to fit, and the measurement below already does
            // that.
            AskSourcesRow(
                sources: answer.sources,
                title: { source in
                    AskSeriesResolution.sourceHeading(for: source, in: job.seriesScope) {
                        model.title(inSpineItem: $0.passage.spineIndex, atOffset: $0.passage.start)
                    }
                },
                canOpen: { canOpenSource($0, scope: job.seriesScope) },
                onOpen: openInTheBook,
            )

            // The reader sent this to Apple's servers and the device answered:
            // said, because it is not what they chose.
            if job.fellBackToDevice {
                Text(Self.fellBackSentence(for: job.fallback ?? .unreachable))
                    .font(Typography.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ask.fellBack")
            }

            // Kept on the scope/boundary rather than written here, so the
            // popover and the sheet cannot come to word the same claim differently.
            Text(job.scopeFooter)
                .font(Typography.footnote)
                .foregroundStyle(Palette.inkTertiary)
                .fixedSize(horizontal: false, vertical: true)

            if job.canFollowUp, choices.contains(job.answerer) {
                HStack(spacing: Metrics.spacing8) {
                    TextField("Ask a follow-up…", text: $followUp)
                        .textFieldStyle(.plain)
                        .font(Typography.body)
                        .foregroundStyle(Palette.ink)
                        .submitLabel(.go)
                        .focused($followUpFocused)
                        .onSubmit(sendFollowUp)
                        .accessibilityIdentifier("ask.followUpField")

                    if !followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: sendFollowUp) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title3)
                                .foregroundStyle(Palette.tangerine)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Send follow-up")
                    }
                }
                .padding(Metrics.spacing12)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Metrics.radiusMedium))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.radiusMedium)
                        .strokeBorder(Palette.border, lineWidth: 1)
                }
            } else if job.isConversationFull {
                Text("This conversation has reached the model's memory limit. Start a new question to keep going.")
                    .font(Typography.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ask.conversationFull")
            } else if job.reachedFollowUpLimit {
                Text("This conversation has reached the \(AskJob.followUpLimit) follow-up limit. Start a new question to keep going.")
                    .font(Typography.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ask.followUpLimit")
            }

            HStack(spacing: Metrics.spacing16) {
                Button("Ask another") {
                    followUp = ""
                    coordinator.discard(bookUUID: model.book.uuid)
                }
                    .font(Typography.callout.weight(.semibold))
                    .foregroundStyle(Palette.tangerine)
                // Non-expiring: an answer is the reader's, and a Copy that
                // silently empties itself after two minutes is a Copy that
                // sometimes does nothing.
                Button("Copy") { Clipboard.copy(answer.text, lifetime: nil) }
                    .font(Typography.callout)
                    .foregroundStyle(Palette.inkSecondary)
                Spacer()
            }
        }
        // Measured here rather than on the whole sheet: this is the state that
        // can outgrow a medium detent, and the others must not drag it open.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            onContentHeight?(height)
        }
    }

    private func sendFollowUp() {
        let asked = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty else { return }
        guard coordinator.followUp(asked, bookUUID: model.book.uuid) != nil else { return }
        followUpFocused = false
        followUp = ""
    }

    @ViewBuilder
    private func earlierExchanges(_ earlier: [AskJob.Exchange], scope: AskScope?) -> some View {
        ForEach(earlier) { exchange in
            VStack(alignment: .leading, spacing: Metrics.spacing12) {
                askedQuestion(exchange.question)

                Text(exchange.answer.text)
                    .font(Typography.body)
                    .foregroundStyle(Palette.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                AskSourcesRow(
                    sources: exchange.answer.sources,
                    title: { source in
                        AskSeriesResolution.sourceHeading(for: source, in: scope) {
                            model.title(inSpineItem: $0.passage.spineIndex, atOffset: $0.passage.start)
                        }
                    },
                    canOpen: { canOpenSource($0, scope: scope) },
                    onOpen: openInTheBook,
                )

                Divider()
                    .overlay(Palette.border)
            }
        }
    }

    /// Leaves for the cited paragraph.
    ///
    /// A departure rather than a detour, and deliberately so: closing the sheet
    /// discards the answer — that is what `sheetDismissed` does with an answered
    /// job, and what keeps "nothing is written down" true — so the reader who
    /// taps a source has chosen the book over the answer. The excerpt is read
    /// out of the source before the sheet goes, because the job it belongs to
    /// goes with it.
    private func canOpenSource(_ source: AskSource, scope: AskScope?) -> Bool {
        scope != nil
            ? source.passage.bookUUID == model.book.uuid
            : (source.passage.bookUUID.isEmpty || source.passage.bookUUID == model.book.uuid)
    }

    private func openInTheBook(_ source: AskSource) {
        let passage = source.passage
        dismiss()
        Task { await model.go(to: passage) }
    }

    // MARK: - Failure and unavailability

    private func failed(_ job: AskJob, _ failure: AskFailure) -> some View {
        let isFollowUp = !job.earlier.isEmpty
        let isMemoryFull = isFollowUp && failure == .tooMuchContext
        return VStack(alignment: .leading, spacing: Metrics.spacing16) {
            earlierExchanges(job.earlier, scope: job.seriesScope)

            askedQuestion(job.question)
            Text(
                isMemoryFull
                    ? "This conversation has reached the model's memory limit, so this follow-up couldn't be answered at full quality."
                    : failure.message(
                        deviceNoun: AskDevice.noun, answerer: job.answeredBy,
                        chatGPTPlan: job.usesChatGPTPlan,
                    ),
            )
                .font(Typography.body)
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(isMemoryFull ? "ask.conversationFull" : "ask.failureMessage")
            if isMemoryFull {
                Text(job.scopeFooter)
                    .font(Typography.footnote)
                    .foregroundStyle(Palette.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Metrics.spacing16) {
                // The place the reader chose, again — not wherever the switch
                // in Settings happens to point now. Not offered once that
                // place has been switched off: the reader turned it off, and
                // a retry must not send the book there anyway.
                if choices.contains(job.answerer) {
                    if isMemoryFull {
                        Button("Ask in a new chat") {
                            followUp = ""
                            coordinator.ask(
                                job.question, in: model, answerer: job.answerer,
                                seriesScope: job.seriesScope,
                            )
                        }
                        .font(Typography.callout.weight(.semibold))
                        .foregroundStyle(Palette.tangerine)
                        .accessibilityIdentifier("ask.newChatFromFull")
                    } else {
                        Button("Try again") {
                            if isFollowUp {
                                coordinator.followUp(job.question, bookUUID: model.book.uuid)
                            } else {
                                coordinator.ask(
                                    job.question, in: model, answerer: job.answerer,
                                    seriesScope: job.seriesScope,
                                )
                            }
                        }
                        .font(Typography.callout.weight(.semibold))
                        .foregroundStyle(Palette.tangerine)
                    }
                }
                if isFollowUp {
                    Button("Ask another") {
                        followUp = ""
                        coordinator.discard(bookUUID: model.book.uuid)
                    }
                    .font(Typography.callout)
                    .foregroundStyle(Palette.inkSecondary)
                }
                // Apple's servers or the reader's provider refused, ran out or
                // could not be reached: the device may well answer, and asking
                // it is the reader's call — where it can answer at all.
                if !isFollowUp, job.answeredBy != .device, failure.offersDeviceInstead, availability.isReady {
                    Button("Answer on this \(AskDevice.noun)") {
                        coordinator.ask(job.question, in: model, answerer: .device)
                    }
                    .font(Typography.callout)
                    .foregroundStyle(Palette.tangerine)
                    .accessibilityIdentifier("ask.answerOnDevice")
                }
                Button("Done") { dismiss() }
                    .font(Typography.callout)
                    .foregroundStyle(Palette.inkSecondary)
                Spacer()
            }
        }
    }

    static func fellBackSentence(for reason: AskJob.Fallback) -> String {
        switch reason {
        case .unreachable:
            "Couldn't reach Apple's servers, so this was answered on your \(AskDevice.noun)."
        case .declined:
            "Apple's servers declined this one, so it was answered on your \(AskDevice.noun)."
        }
    }

    /// One sentence, and never a toggle: a switch that can do nothing is worse
    /// than an explanation.
    private var unavailable: some View {
        Text(Self.unavailableSentence(for: availability))
            .font(Typography.body)
            .foregroundStyle(Palette.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// What the sheet says when the device could answer but is not ready to.
    ///
    /// Both of those states end with the way to hide the button, because Ask is
    /// on by default: a reader who opened this sheet by tapping a sparkle they
    /// never asked for needs the way out as much as the way forward.
    static func unavailableSentence(for availability: AskAvailability) -> String {
        switch availability {
        case .appleIntelligenceOff:
            "Apple Intelligence is turned off. \(AskDevice.turnOnSentence) \(AskDevice.hideButtonSentence)"
        case .modelDownloading:
            "Apple Intelligence is still downloading its model to this \(AskDevice.noun). Asking will work once it finishes. \(AskDevice.hideButtonSentence)"
        case .available:
            ""
        case .unsupportedDevice, .unsupportedOnThisPlatform:
            "This \(AskDevice.noun) doesn't support Apple Intelligence, so asking isn't available here."
        }
    }

    private func askedQuestion(_ text: String) -> some View {
        Text(text)
            .font(Typography.callout.weight(.semibold))
            .foregroundStyle(Palette.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: -

/// Three bars where the answer will be, sweeping.
///
/// A shimmer rather than a spinner because the wait is five to thirty seconds
/// and the shape of what is coming is known: a spinner says "something is
/// happening", these say "prose is coming, here". They are replaced the moment
/// the first words stream in.
private struct PlaceholderBars: View {
    private static let widths: [CGFloat] = [1.0, 0.92, 0.6]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.spacing8) {
            ForEach(Array(Self.widths.enumerated()), id: \.offset) { index, fraction in
                Capsule()
                    .phaseAnimator([false, true]) { bar, lit in
                        bar.foregroundStyle(lit ? Palette.borderStrong : Palette.border)
                    } animation: { _ in
                        // Staggered, so the three read as one sweep down the
                        // paragraph rather than three things blinking together.
                        .easeInOut(duration: 0.9).delay(Double(index) * 0.12)
                    }
                    .frame(height: 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Scaled rather than measured: a `GeometryReader` per bar
                    // would be three layout passes for a shape whose only job
                    // is to be roughly the width of a line of prose.
                    .scaleEffect(x: fraction, anchor: .leading)
            }
        }
        .accessibilityLabel("Working out the answer")
    }
}
#endif
