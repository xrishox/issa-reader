#if !os(tvOS)
import IssaAsk
import IssaUI
import SwiftUI

/// Settings' row for Ask AI (01): where questions start, in a word.
///
/// Its own view, reading availability for itself, so Settings' list does not
/// carry Ask's state and the subtitle is right the moment the list is shown.
struct AskAISettingsRow: View {
    @Environment(PlaybackSettings.self) private var settings
    @Environment(AskCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var availability = AskAvailability.current()
    @State private var cloud: CloudAvailability = .unavailable(reason: "not read yet")

    var body: some View {
        NavigationLink {
            AskAISettingsPage().settingsPage()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Palette.tangerinePressed)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AskAICopy.rowTitle)
                        .foregroundStyle(Palette.ink)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(Palette.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityIdentifier("settings.ask")
        .task {
            coordinator.keys.refresh()
            availability = coordinator.deviceAvailability()
            cloud = coordinator.cloudAvailability()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                availability = coordinator.deviceAvailability()
                cloud = coordinator.cloudAvailability()
            }
        }
    }

    private var subtitle: String {
        AskAISettingsRow.subtitle(
            askEnabled: settings.askEnabled,
            registered: coordinator.keys.registered,
            deviceSupported: AskDefaults.supported(availability),
            defaultPlace: AskDefaults.defaultAnswerer(
                stored: settings.askDefaultAnswerer,
                offered: AskDefaults.offered(
                    settings: settings, registered: coordinator.keys.registered,
                    deviceSupported: AskDefaults.supported(availability),
                    cloudOffered: availability.isReady && cloud.offersSwitch,
                ),
                registered: coordinator.keys.registered,
            ),
        )
    }

    /// Off; this device, with a nudge towards an account; or where questions
    /// start. A device that cannot answer, with nothing connected, has
    /// nowhere to start: "None yet".
    static func subtitle(
        askEnabled: Bool, registered: [ProviderKind], deviceSupported: Bool, defaultPlace: AskAnswerer?,
    ) -> String {
        guard askEnabled else { return AskAICopy.rowOff }
        guard let defaultPlace else { return AskAICopy.defaultNone }
        if registered.isEmpty, defaultPlace == .device, deviceSupported { return AskAICopy.rowNothingConnected }
        return AskAICopy.rowStartsWith(AskDefaults.choiceTitle(defaultPlace))
    }
}

/// Ask AI's own page (02–05): the switch, where questions start, every place
/// a question can be answered with what each sends, and the search model.
///
/// Several places can be on at once and one of them is the default. Nothing
/// that sends a question anywhere is turned on here without the reader first
/// seeing what it sends: Apple's servers ask once (07), and an account is
/// added through screens that show it before anything is stored (08–18).
struct AskAISettingsPage: View {
    @Environment(PlaybackSettings.self) private var settings
    @Environment(AskCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var availability = AskAvailability.current()
    @State private var cloud: CloudAvailability = .unavailable(reason: "not read yet")
    @State private var addAccount: AskAddAccountStart?
    @State private var showsAppleConsent = false

    private var deviceSupported: Bool { AskDefaults.supported(availability) }
    private var registered: [ProviderKind] { coordinator.keys.registered }
    private var offered: [AskAnswerer] {
        AskDefaults.offered(
            settings: settings, registered: registered, deviceSupported: deviceSupported,
            cloudOffered: availability.isReady && cloud.offersSwitch,
        )
    }

    private var defaultPlace: AskAnswerer? {
        AskDefaults.defaultAnswerer(stored: settings.askDefaultAnswerer, offered: offered, registered: coordinator.keys.registered)
    }

    var body: some View {
        @Bindable var settings = settings
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                title
                // The switch at the row's end on every platform: the Mac's
                // own switch style sits right after its label.
                HStack(spacing: 12) {
                    Image(systemName: "sparkle")
                        .foregroundStyle(Palette.tangerinePressed)
                        .accessibilityHidden(true)
                    Text(AskAICopy.masterTitle)
                        .foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle(AskAICopy.masterTitle, isOn: $settings.askEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .tint(Palette.tangerine)
                        .accessibilityIdentifier("settings.ask.toggle")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .askRowGroup()
                if settings.askEnabled {
                    AskSectionNote(text: AskAICopy.spoilers)
                    defaultSection
                    AskSectionHeader(title: AskAICopy.placesHeader)
                    VStack(spacing: 12) {
                        deviceCard
                        if showsAppleCard { appleCard }
                        accountsCard
                    }
                    AskSectionHeader(title: AskAICopy.skipParatextHeader)
                    HStack(spacing: 12) {
                        Text(AskAICopy.skipParatextTitle)
                            .foregroundStyle(Palette.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Toggle(AskAICopy.skipParatextTitle, isOn: $settings.askSkipParatext)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .tint(Palette.tangerine)
                            .accessibilityIdentifier("settings.ask.skipParatext")
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .askRowGroup()
                    AskSectionNote(text: AskAICopy.skipParatextNote)
                } else {
                    AskSectionNote(text: AskAICopy.masterOffNote)
                        .accessibilityIdentifier("settings.ask.offNote")
                }
                // Outside the switch: with Ask off, a model already downloaded
                // or still downloading keeps its card, so ~307 MB is never left
                // on the device with no Remove and no Cancel.
                if Self.offersSearchModel(
                    availability: availability, providers: registered, askEnabled: settings.askEnabled,
                    modelState: coordinator.embeddingModelState,
                    hardwareSupported: coordinator.isEmbeddingModelHardwareSupported,
                ) {
                    AskSectionHeader(title: AskAICopy.betterHeader)
                    AskSearchModelCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
            .frame(maxWidth: 700, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.paper)
        .navigationTitle(AskAICopy.pageTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
        .accessibilityIdentifier("screen.askAI")
        .sheet(item: $addAccount) { start in
            AskAddAccountSheet(start: start)
        }
        .sheet(isPresented: $showsAppleConsent) {
            AskAppleServersConsent {
                settings.askAppleServersAgreed = true
                settings.askAppleServersOn = true
            }
        }
        // Read again when the app comes forward: the reader may have just been
        // to the system's Settings to turn Apple Intelligence on.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() }
        }
        .onChange(of: settings.askSkipParatext) { _, enabled in
            coordinator.setSkipParatext(enabled)
        }
        .task {
            coordinator.setSkipParatext(settings.askSkipParatext)
            refresh()
        }
    }

    private func refresh() {
        coordinator.keys.refresh()
        availability = coordinator.deviceAvailability()
        cloud = coordinator.cloudAvailability()
    }

    // MARK: - Title

    private var title: some View {
        HStack(spacing: 10) {
            Text(AskAICopy.pageTitle)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(Palette.ink)
                .accessibilityAddTraits(.isHeader)
            BetaPill()
        }
        .padding(.horizontal, 2)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    // MARK: - Start questions with

    @ViewBuilder
    private var defaultSection: some View {
        AskSectionHeader(title: AskAICopy.defaultHeader)
        Group {
            #if os(macOS)
            // A pop-up in the Settings window, as a Mac reader expects.
            HStack {
                Text(AskAICopy.defaultRow).foregroundStyle(Palette.ink)
                Spacer()
                if offered.isEmpty {
                    if registered.isEmpty {
                        Button(AskAICopy.defaultNone) { addAccount = .options }
                    } else {
                        Text(AskAICopy.defaultNone).foregroundStyle(Palette.inkSecondary)
                    }
                } else {
                    Picker(AskAICopy.defaultRow, selection: defaultBinding) {
                        ForEach(AskDefaults.defaultFirst(offered, default: defaultPlace), id: \.self) {
                            Text(choiceTitle($0)).tag($0)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            #else
            if defaultPlace != nil || !registered.isEmpty {
                // With accounts connected but every one switched off there is
                // no default, and the picker is where that is explained: its
                // Off section says how to turn one back on. Adding the same
                // account again would only replace its key.
                NavigationLink {
                    AskDefaultPicker().settingsPage()
                } label: {
                    defaultRowLabel(defaultPlace.map { AskDefaults.choiceTitle($0) } ?? AskAICopy.defaultNone)
                }
            } else {
                Button { addAccount = .options } label: { defaultRowLabel(AskAICopy.defaultNone) }
            }
            #endif
        }
        .buttonStyle(.plain)
        .askRowGroup()
        .accessibilityIdentifier("settings.ask.default")
        AskSectionNote(text: defaultPlace == nil && registered.isEmpty ? AskAICopy.defaultNoteNone : AskAICopy.defaultNote)
    }

    private func defaultRowLabel(_ value: String) -> some View {
        HStack(spacing: 8) {
            Text(AskAICopy.defaultRow).foregroundStyle(Palette.ink)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(Palette.inkSecondary)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.inkTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private var defaultBinding: Binding<AskAnswerer> {
        Binding(
            get: { defaultPlace ?? .device },
            set: { AskDefaults.setDefault($0, settings: settings) },
        )
    }

    private func choiceTitle(_ answerer: AskAnswerer) -> String {
        AskDefaults.choiceTitle(
            answerer,
            model: answerer.provider.flatMap { coordinator.keys.registration(for: $0)?.model.displayName },
        )
    }

    // MARK: - On this device

    private var deviceCard: some View {
        let supported = deviceSupported
        return AskPlaceCard(
            symbol: AskDevice.symbol,
            tone: supported ? Palette.Band.device : Palette.Band.warning,
            title: AskAICopy.deviceTitle,
            isDefault: defaultPlace == .device,
            subtitle: AskAICopy.deviceSubtitle,
            disclosure: supported ? .device : .warning(AskAICopy.deviceUnavailableBand),
            facts: supported
                ? [AskFact(symbol: "creditcard", text: AskAICopy.factFree),
                   AskFact(symbol: "icloud.slash", text: AskAICopy.factOffline)]
                : [AskFact(symbol: "key", text: AskAICopy.deviceUnavailableFact)],
            identifier: "settings.ask.place.device",
        ) {
            if supported {
                Label(AskAICopy.deviceTrailing, systemImage: "checkmark")
                    .font(.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .labelStyle(.titleAndIcon)
                    .fixedSize()
            } else {
                Text(AskAICopy.deviceUnavailableTrailing)
                    .font(.footnote)
                    .foregroundStyle(Palette.inkSecondary)
                    .fixedSize()
            }
        } content: {
            if let sentence = Self.deviceNotReadySentence(for: availability) {
                Text(sentence)
                    .font(.footnote)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.ask.device.notReady")
            }
        }
    }

    /// The line under the device's card while Apple Intelligence is off or
    /// still downloading: today's sentences, which say what the reader can do.
    static func deviceNotReadySentence(for availability: AskAvailability) -> String? {
        switch availability {
        case .appleIntelligenceOff:
            "Apple Intelligence is turned off. \(AskDevice.turnOnSentence)"
        case .modelDownloading:
            "Apple Intelligence is still downloading its model to this \(AskDevice.noun). Asking will work once it finishes."
        case .available, .unsupportedDevice, .unsupportedOnThisPlatform:
            nil
        }
    }

    // MARK: - Apple's servers

    /// Drawn wherever the servers could ever be used from here, and where
    /// this device has no Apple Intelligence to use them with (disabled, to
    /// say why). Not drawn where this build or system cannot reach them at
    /// all: a switch that could never work is not offered.
    private var showsAppleCard: Bool {
        cloud.offersSwitch || !availability.isReady
    }

    private var appleCard: some View {
        let usable = availability.isReady && cloud.offersSwitch
        let on = Binding(
            get: { settings.askAppleServersOn && usable },
            set: { turnOn in
                if turnOn, !settings.askAppleServersAgreed {
                    // Not on until the reader has read what is sent and said so.
                    showsAppleConsent = true
                } else {
                    settings.askAppleServersOn = turnOn
                }
            },
        )
        return AskPlaceCard(
            symbol: "cloud",
            tone: Palette.Band.apple,
            title: AskAICopy.appleTitle,
            isDefault: defaultPlace == .cloud,
            subtitle: usable ? AskAICopy.appleSubtitle : AskAICopy.appleSubtitleUnavailable,
            disclosure: .apple,
            facts: [
                AskFact(symbol: "creditcard", text: AskAICopy.appleFactCost),
                AskFact(symbol: "arrow.counterclockwise", text: AskAICopy.appleFactFallback),
            ],
            governedBy: .apple,
            identifier: "settings.ask.place.apple",
        ) {
            Toggle(AskAICopy.appleSwitch, isOn: on)
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Palette.tangerine)
                .disabled(!usable)
                .accessibilityLabel(AskAICopy.appleSwitch)
                .accessibilityIdentifier("settings.ask.appleServers")
        }
        .opacity(usable ? 1 : 0.6)
    }

    // MARK: - Your AI accounts

    private var accountsCard: some View {
        AskPlaceCard(
            symbol: "key",
            tone: Palette.Band.provider,
            title: AskAICopy.accountsTitle,
            subtitle: AskAICopy.accountsSubtitle,
            disclosure: .accounts,
            facts: [
                AskFact(symbol: "creditcard", text: AskAICopy.accountsFactCost),
                AskFact(symbol: "arrow.counterclockwise", text: AskAICopy.accountsFactFallback),
            ],
            governedBy: .accounts,
            identifier: "settings.ask.place.accounts",
        ) {
            EmptyView()
        } content: {
            VStack(spacing: 0) {
                ForEach(Array(accountSlots.enumerated()), id: \.element.method) { index, slot in
                    if index > 0 {
                        Rectangle().fill(Palette.border).frame(height: 1).padding(.leading, 54)
                    }
                    AskAccountRow(
                        slot: slot,
                        isDefault: defaultPlace == AskAnswerer(slot.method.kind),
                        onAdd: { addAccount = $0 },
                    )
                }
            }
            .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(AskAICopy.accountsNote)
                .font(.footnote)
                .foregroundStyle(Palette.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The card's three rows, from what the Keychain holds.
    private var accountSlots: [AskAccountSlot] { Self.accountSlots(keys: coordinator.keys) }

    /// The three rows as the Keychain stands; the add sheet's three ways say
    /// the same of what each would replace.
    static func accountSlots(keys: AIKeys) -> [AskAccountSlot] {
        var connected: [ProviderKind: AIKeys.AuthMethod] = [:]
        var lost: [ProviderKind: AIKeys.AuthMethod] = [:]
        for kind in AskDefaults.providerOrder {
            connected[kind] = keys.registration(for: kind)?.authMethod
            lost[kind] = keys.unreadableRegistration(for: kind)?.authMethod
        }
        return accountSlots(connected: connected, lost: lost)
    }

    /// The three ways to connect an account, each its own row, in a fixed
    /// order: a ChatGPT account, an OpenAI key, an Anthropic key.
    ///
    /// A way that is connected shows the account; one whose key or sign-in no
    /// longer reads says so. Every other way is offered with its own Add,
    /// which opens that way's page directly: a reader who chose an OpenAI key
    /// is not asked to choose again. ChatGPT and an OpenAI key are never both
    /// kept, so with one of them connected the other says it replaces it.
    ///
    /// - Parameters:
    ///   - connected: how each provider whose key or sign-in reads is connected.
    ///   - lost: how each provider whose key or sign-in no longer reads was.
    static func accountSlots(
        connected: [ProviderKind: AIKeys.AuthMethod],
        lost: [ProviderKind: AIKeys.AuthMethod],
    ) -> [AskAccountSlot] {
        AskAccountMethod.allCases.map { method in
            let kind = method.kind
            if connected[kind] == method.authMethod { return .connected(method) }
            if lost[kind] == method.authMethod { return .lost(method) }
            let other = connected[kind] ?? lost[kind]
            let subtitle = switch (method, other) {
            case (.chatGPT, .apiKey?): AskAICopy.addReplacesKey
            case (.openAIKey, .chatGPTOAuth?): AskAICopy.addReplacesChatGPT
            default: method.subtitle
            }
            return .add(method, subtitle: subtitle)
        }
    }

    // MARK: - Search model

    /// Whether the search model's card is shown.
    ///
    /// Shown whenever Ask can actually answer (device ready or a provider
    /// registered) and Ask is enabled — and also kept visible when a model is
    /// already downloaded or downloading so turning Ask off never strands
    /// ~307 MB on disk with no way to remove it. Never offered as a download
    /// that nothing here would use.
    static func offersSearchModel(
        availability: AskAvailability,
        providers: [ProviderKind],
        askEnabled: Bool,
        modelState: EmbeddingModelState,
        hardwareSupported: Bool = true,
    ) -> Bool {
        switch modelState {
        case .ready, .downloading:
            return true
        case .notInstalled, .failed:
            return hardwareSupported && askEnabled && (availability.isReady || !providers.isEmpty)
        }
    }
}

/// One of the three ways to connect an account, as the accounts card lists
/// them: each is its own row, and its Add opens its own page.
enum AskAccountMethod: CaseIterable, Hashable {
    case chatGPT
    case openAIKey
    case anthropicKey

    var kind: ProviderKind { self == .anthropicKey ? .anthropic : .openAI }

    var authMethod: AIKeys.AuthMethod { self == .chatGPT ? .chatGPTOAuth : .apiKey }

    /// Where its Add opens the add sheet: straight to this way's own page.
    var start: AskAddAccountStart {
        switch self {
        case .chatGPT: .chatGPT
        case .openAIKey: .key(.openAI)
        case .anthropicKey: .key(.anthropic)
        }
    }

    @MainActor var title: String {
        switch self {
        case .chatGPT: AskAICopy.addChatGPTTitle
        case .openAIKey: AskAICopy.addOpenAIKeyTitle
        case .anthropicKey: AskAICopy.addAnthropicKeyTitle
        }
    }

    @MainActor var subtitle: String {
        switch self {
        case .chatGPT: AskAICopy.addChatGPTSubtitle
        case .openAIKey: AskAICopy.addOpenAIKeySubtitle
        case .anthropicKey: AskAICopy.addAnthropicKeySubtitle
        }
    }

    var identifier: String {
        switch self {
        case .chatGPT: "chatGPT"
        case .openAIKey: "openAIKey"
        case .anthropicKey: "anthropicKey"
        }
    }
}

/// What one row of the accounts card shows.
enum AskAccountSlot: Hashable {
    /// Connected this way: the account, its page and its switch.
    case connected(AskAccountMethod)
    /// Connected this way once, and the Keychain no longer gives it back.
    case lost(AskAccountMethod)
    /// Not connected this way: an Add, with what it costs, or what it replaces.
    case add(AskAccountMethod, subtitle: String)

    var method: AskAccountMethod {
        switch self {
        case let .connected(method), let .lost(method), let .add(method, _): method
        }
    }
}

extension [AskAccountSlot] {
    /// What a way's Add says beside it: what it costs, or what it replaces.
    /// A way connected, or lost, says what it costs, as a way to connect.
    @MainActor func addSubtitle(for method: AskAccountMethod) -> String {
        for case let .add(candidate, subtitle) in self where candidate == method { return subtitle }
        return method.subtitle
    }
}

/// One row of the accounts card.
///
/// Connected, it is two controls: the name and model, which open the
/// provider's page, and the switch that offers it in Ask or not. Not
/// connected, it is the way to connect, with an Add button that opens that
/// way's own page. A key or sign-in the Keychain would not give back says
/// so, and opens the way to enter it again.
struct AskAccountRow: View {
    let slot: AskAccountSlot
    let isDefault: Bool
    let onAdd: (AskAddAccountStart) -> Void
    @Environment(AskCoordinator.self) private var coordinator
    @Environment(PlaybackSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var kind: ProviderKind { slot.method.kind }

    var body: some View {
        switch slot {
        case .connected:
            if let registration = coordinator.keys.registration(for: kind) {
                connected(registration)
            }
        case let .lost(method):
            Button {
                onAdd(method.start)
            } label: {
                identity(
                    title: kind.displayName,
                    isDefault: isDefault,
                    symbol: "key",
                    tone: Palette.Band.warning,
                    subtitle: method == .chatGPT ? AskAICopy.accountSignInAgain : AskAICopy.accountKeyAgain,
                    subtitleColor: Palette.alert,
                    chevron: true,
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        case let .add(method, subtitle):
            // At the accessibility sizes Add goes under the way's name: beside
            // it, the pill left the name a column a word wide ("An-thropic").
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                // Not the default badge: an Add row is not the account,
                // even beside the other way into the same provider.
                identity(
                    title: method.title, isDefault: false, symbol: "key", tone: Palette.Band.neutral,
                    subtitle: subtitle, chevron: false,
                )
                Button {
                    onAdd(method.start)
                } label: {
                    Text(AskAICopy.accountAdd)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.tangerineText.color)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(Palette.Band.provider.badge.color, in: Capsule())
                }
                .buttonStyle(.plain)
                // Under the name, not the icon, when stacked.
                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 42 : 0)
                .accessibilityLabel("\(AskAICopy.accountAdd) \(method.title)")
                .accessibilityIdentifier("settings.ask.add.\(method.identifier)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private func connected(_ registration: AIKeys.Registration) -> some View {
        let on = Binding(
            get: { !settings.askProvidersOff.contains(kind.rawValue) },
            set: { AskDefaults.setProvider(kind, on: $0, settings: settings) },
        )
        let subtitle = registration.authMethod == .chatGPTOAuth
            ? AskAICopy.accountSubtitleChatGPT(registration.model.displayName)
            : AskAICopy.accountSubtitleKey(registration.model.displayName)
        return HStack(spacing: 12) {
            NavigationLink {
                AskProviderManagePage(kind: kind).settingsPage()
            } label: {
                identity(
                    title: kind.displayName, isDefault: isDefault, symbol: "person", tone: Palette.Band.provider,
                    subtitle: subtitle, chevron: true,
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings.ask.account.\(kind.rawValue).manage")
            Rectangle()
                .fill(Palette.borderStrong)
                .frame(width: 1, height: 32)
                .accessibilityHidden(true)
            Toggle(AskAICopy.accountSwitch(kind), isOn: on)
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Palette.tangerine)
                .accessibilityLabel(AskAICopy.accountSwitch(kind))
                .accessibilityIdentifier("settings.ask.account.\(kind.rawValue).switch")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func identity(
        title: String, isDefault: Bool, symbol: String, tone: BandTone, subtitle: String,
        subtitleColor: Color = Palette.inkSecondary, chevron: Bool,
    ) -> some View {
        HStack(spacing: 10) {
            AskIconCircle(symbol: symbol, tone: tone, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                AskTitleWithBadge(title: title, isDefault: isDefault, font: .body.weight(.semibold))
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(subtitleColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.inkTertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 06 Default

/// Where new questions start: every place that is on, and the reader's
/// providers that are switched off, greyed, with how to turn them back on.
struct AskDefaultPicker: View {
    @Environment(PlaybackSettings.self) private var settings
    @Environment(AskCoordinator.self) private var coordinator
    @State private var availability = AskAvailability.current()
    @State private var cloud: CloudAvailability = .unavailable(reason: "not read yet")

    private var offered: [AskAnswerer] {
        AskDefaults.offered(
            settings: settings, registered: coordinator.keys.registered,
            deviceSupported: AskDefaults.supported(availability),
            cloudOffered: availability.isReady && cloud.offersSwitch,
        )
    }

    var body: some View {
        let chosen = AskDefaults.defaultAnswerer(stored: settings.askDefaultAnswerer, offered: offered, registered: coordinator.keys.registered)
        let off = AskDefaults.switchedOff(registered: coordinator.keys.registered, providersOff: settings.askProvidersOff)
        List {
            Section {
                ForEach(AskDefaults.defaultFirst(offered, default: chosen), id: \.self) { place in
                    Button {
                        AskDefaults.setDefault(place, settings: settings)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(title(place)).foregroundStyle(Palette.ink)
                                chip(place)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if place == chosen {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Palette.tangerinePressed)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(place == chosen ? .isSelected : [])
                    .accessibilityIdentifier("ask.default.\(AskDefaults.settingsValue(place))")
                }
            } header: {
                VStack(alignment: .leading, spacing: 16) {
                    Text(AskAICopy.pickerIntro)
                        .font(.subheadline)
                        .foregroundStyle(Palette.inkSecondary)
                        .textCase(nil)
                    Text(AskAICopy.pickerOn)
                }
            }
            .paperRowBackground()
            if !off.isEmpty {
                Section {
                    ForEach(off, id: \.self) { kind in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title(AskAnswerer(kind))).foregroundStyle(Palette.inkSecondary)
                            Text(AskAICopy.pickerOffSubtitle)
                                .font(.footnote)
                                .foregroundStyle(Palette.inkSecondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("ask.default.off.\(kind.rawValue)")
                    }
                } header: {
                    Text(AskAICopy.pickerOff)
                } footer: {
                    Text(AskAICopy.pickerFooter).foregroundStyle(Palette.inkSecondary)
                }
                .paperRowBackground()
            } else {
                Section {} footer: {
                    Text(AskAICopy.pickerFooter).foregroundStyle(Palette.inkSecondary)
                }
            }
        }
        .paperListBackground()
        .navigationTitle(AskAICopy.pickerTitle)
        .accessibilityIdentifier("screen.ask.default")
        .task {
            availability = coordinator.deviceAvailability()
            cloud = coordinator.cloudAvailability()
        }
    }

    private func title(_ place: AskAnswerer) -> String {
        AskDefaults.choiceTitle(
            place, model: place.provider.flatMap { coordinator.keys.registration(for: $0)?.model.displayName },
        )
    }

    private func chip(_ place: AskAnswerer) -> some View {
        switch place {
        case .device:
            AskChip(symbol: "lock", title: AskAICopy.chipDevice, tone: Palette.Band.device)
        case .cloud:
            AskChip(symbol: "arrow.up.right", title: AskAICopy.chipApple, tone: Palette.Band.apple)
        case .anthropic, .openAI:
            AskChip(
                symbol: "arrow.up.right", title: AskAICopy.chipProvider(place.provider ?? .anthropic),
                tone: Palette.Band.provider,
            )
        }
    }
}

// MARK: - 07 Apple's servers

/// What turning Apple's servers on means, before it is on: the route, what is
/// sent, what it costs and whose policy governs it. Only **Turn On** turns it on.
struct AskAppleServersConsent: View {
    let onTurnOn: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AskRoute(destination: AskAICopy.routeApple, symbol: "cloud", tone: Palette.Band.apple)
                Text(AskAICopy.appleConsentTitle)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(AskAICopy.appleConsentBody)
                    .foregroundStyle(Palette.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                AskDisclosureBand(disclosure: .apple)
                VStack(alignment: .leading, spacing: 8) {
                    AskFactRow(fact: AskFact(symbol: "creditcard", text: AskAICopy.appleFactCost))
                    AskFactRow(fact: AskFact(symbol: "arrow.counterclockwise", text: AskAICopy.appleFactFallback))
                }
                AskGovernedBy.apple
                VStack(spacing: 8) {
                    Button(AskAICopy.appleConsentOn) {
                        onTurnOn()
                        dismiss()
                    }
                    .buttonStyle(AskPrimaryButtonStyle())
                    .accessibilityIdentifier("ask.appleServers.turnOn")
                    Button(AskAICopy.appleConsentNotNow) { dismiss() }
                        .buttonStyle(AskTextButtonStyle())
                        .padding(.vertical, 10)
                        .accessibilityIdentifier("ask.appleServers.notNow")
                }
                .padding(.top, 8)
            }
            .padding(24)
        }
        .background(Palette.paper)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #if os(macOS)
        // A scroller in a Mac sheet takes no height from what it holds, and
        // without one the sheet folds to nothing over Turn On.
        .frame(minWidth: 440, idealWidth: 480, minHeight: 440, idealHeight: 480)
        #endif
        .accessibilityIdentifier("screen.ask.appleServers")
    }
}

/// This device, a dashed line, and where a question would go.
struct AskRoute: View {
    let destination: String
    let symbol: String
    let tone: BandTone

    var body: some View {
        HStack(spacing: 16) {
            endpoint(symbol: "iphone", title: AskDefaults.choiceTitle(.device), tone: Palette.Band.neutral)
            Line()
                .stroke(Palette.tangerine, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                .frame(width: 64, height: 2)
            endpoint(symbol: symbol, title: destination, tone: tone)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(AskDefaults.choiceTitle(.device)) to \(destination)")
    }

    private func endpoint(symbol: String, title: String, tone: BandTone) -> some View {
        VStack(spacing: 6) {
            AskIconCircle(symbol: symbol, tone: tone, size: 56)
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.inkSecondary)
        }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            return path
        }
    }
}
#endif
