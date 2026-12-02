#if !os(tvOS)
import Foundation
import IssaAsk

/// Every sentence the Ask AI settings say, in one place (the design's
/// `COPY.md`, word for word).
///
/// Two rules hold for every sentence here that says where a question goes,
/// and `AskCopyRulesTests` walks them all to hold them to it:
///
/// - It says what Issa Reader sends and to whom, or points at a privacy
///   policy. It never says what another company does with what it receives —
///   not what it stores, keeps or trains on, not "private", not "secure".
///   After what is sent comes only "Governed by {Company}'s privacy policy."
/// - It never promises that the book's title, author or chapter names are
///   left out. `BookIdentityScrubber` still does its work; the words do not
///   lean on it.
///
/// One sentence, one point. A second idea is a second line or an icon row.
@MainActor
enum AskAICopy {
    static var device: String { AskDevice.noun }
    static var deviceCapitalised: String { device.prefix(1).uppercased() + device.dropFirst() }

    // MARK: - Bands

    static var bandDevice: String { "Nothing leaves your \(device)" }
    static let bandApple = "Sent to Apple when you ask with it"
    static let bandAccounts = "Sent to the account you ask with"
    static func bandProvider(_ kind: ProviderKind) -> String { "Sent to \(kind.displayName) when you ask with it" }
    static let bandChatGPT = "Sent to OpenAI when you ask with ChatGPT"
    static func bandKey(_ kind: ProviderKind) -> String { "Sent to \(kind.displayName) when you ask with this key" }
    static let labelQuestion = "Your question"
    static let labelBook = "The book so far"

    static let governedBy = "Governed by"
    static let applePolicyName = "Apple’s privacy policy"
    static func policyName(_ kind: ProviderKind) -> String { "\(kind.displayName)’s privacy policy" }
    /// Apple's general privacy policy. What Apple does with what it is sent is
    /// Apple's to say there; this app says only what it sends.
    static let applePrivacyURL = URL(string: "https://www.apple.com/legal/privacy/")!

    static let badgeDefault = "DEFAULT"
    static let spoilers = "Answers stay within what you’ve read, but they can include spoilers and mistakes."

    // MARK: - 01 Settings row

    static let rowTitle = "Ask AI"
    static var rowNothingConnected: String { "Answers on this \(device) · Add ChatGPT or Claude" }
    static func rowStartsWith(_ place: String) -> String { "Starts with \(place)" }
    static let rowOff = "Off"

    // MARK: - 02–05 The page

    static let pageTitle = "Ask AI"
    /// The switch's title: the one string the sheet's way to hide the button
    /// quotes (`AskDevice.switchTitle`), so the two cannot drift apart.
    static var masterTitle: String { AskDevice.switchTitle }
    static let masterOffNote = "Turn on to see the Ask button while you read. Nothing is set up or sent until you do."
    static let defaultHeader = "Start questions with"
    static let defaultRow = "Default"
    static let defaultNone = "None yet"
    static let defaultNote = "You can pick a different place each time you ask."
    static var defaultNoteNone: String { "Add an AI account to ask on this \(device)." }
    static let placesHeader = "Where answers come from"
    static var deviceTitle: String { "On this \(device)" }
    static let deviceSubtitle = "Apple Intelligence"
    static let deviceTrailing = "Always on"
    static let factFree = "Free"
    static let factOffline = "Works offline"
    static let deviceUnavailableTrailing = "Unavailable"
    static var deviceUnavailableBand: String { "This \(device) can’t run Apple Intelligence." }
    static let deviceUnavailableFact = "You can still ask with your own AI account."
    static let appleTitle = "Apple’s servers"
    static let appleSubtitle = "Needs a connection"
    static let appleSubtitleUnavailable = "Needs Apple Intelligence"
    static let appleSwitch = "Use Apple’s servers"
    static let appleFactCost = "Free, with a daily limit"
    static var appleFactFallback: String { "If Apple can’t answer, this \(device) does" }
    static let accountsTitle = "Your AI accounts"
    static let accountsSubtitle = "ChatGPT, OpenAI or Anthropic"
    static let accountsFactCost = "Uses your ChatGPT plan, or billed to your API key"
    static let accountsFactFallback = "If it can’t answer, you’re told. It’s never sent elsewhere."
    static var accountsNote: String { "Keys and sign-ins stay on this \(device). The switch decides which ones Ask offers." }
    static func accountSubtitleChatGPT(_ model: String) -> String { "ChatGPT account · \(model)" }
    static func accountSubtitleKey(_ model: String) -> String { "API key · \(model)" }
    static let accountSignInAgain = "Sign in again"
    static let accountKeyAgain = "Enter key again"
    static let accountAdd = "Add"
    static func accountSwitch(_ kind: ProviderKind) -> String { "Use \(kind.displayName) in Ask AI" }
    static let betterHeader = "Better answers"
    static let skipParatextHeader = "Book extras"
    static let skipParatextTitle = "Skip intros and previews"
    static let skipParatextNote = "Leaves out introductions, character lists, glossaries and next-book previews so Ask stays inside the story."

    // MARK: - 06 Default picker

    static let pickerTitle = "Default"
    static let pickerIntro = "Where new questions start."
    static let pickerOn = "On"
    static let pickerOff = "Off"
    static let chipDevice = "Nothing leaves"
    static let chipApple = "Sent to Apple"
    static func chipProvider(_ kind: ProviderKind) -> String { "Sent to \(kind.displayName)" }
    static let pickerOffSubtitle = "Turned off. Turn it on in Ask AI to choose it."
    static let pickerFooter = "You can pick a different place each time you ask."

    // MARK: - 07 Apple's servers consent

    static let appleConsentTitle = "Use Apple’s servers?"
    static let appleConsentBody = "Only for questions you send to Apple’s servers, or all of them if you make it your default."
    static let appleConsentOn = "Turn On"
    static let appleConsentNotNow = "Not Now"
    static let routeApple = "Apple"

    // MARK: - 08 Add an AI account

    static let addTitle = "Add an AI account"
    static let addIntro = "Ask with a model from an account you already have."
    static let addChatGPTTitle = "ChatGPT account"
    static let addChatGPTSubtitle = "Use your ChatGPT Plus or Pro plan. No key needed."
    static let addOpenAIKeyTitle = "OpenAI API key"
    static let addOpenAIKeySubtitle = "Billed to your OpenAI account, per question."
    static let addAnthropicKeyTitle = "Anthropic API key"
    static let addAnthropicKeySubtitle = "Billed to your Anthropic account, per question."
    static let anthropicWhy = "Claude needs an API key. Anthropic doesn’t let other apps sign in with a Claude plan."
    static let anthropicWhyLink = "Why?"
    static let anthropicWhyURL = URL(string: "https://code.claude.com/docs/en/legal-and-compliance")!
    static let addFooter = "Each one shows what it sends before you connect. ChatGPT and an OpenAI key can’t both be connected."
    static let addReplacesChatGPT = "Replaces your ChatGPT sign-in"
    static let addReplacesKey = "Replaces your OpenAI key"
    static let addAccountBack = "Add account"
    static let cancel = "Cancel"

    // MARK: - 09–11 ChatGPT

    static let chatGPTTitle = "ChatGPT"
    static let chatGPTIntro = "Use your ChatGPT Plus or Pro plan for Ask AI."
    static let chatGPTFactCost = "Counts toward your ChatGPT plan’s usage limit"
    static let factWhen = "Only when you ask with it, or make it your default"
    static var chatGPTFactSignIn: String { "Your sign-in stays on this \(device)" }
    static let chatGPTAgree = "Agree and Sign In"
    static let useKeyInstead = "Use an API Key Instead"
    static let chatGPTFooter = "You’ll sign in on OpenAI’s website. Nothing about your books is sent until you ask."
    static let chatGPTSigningIn = "Signing in with ChatGPT…"
    static let chatGPTSigningInFooter = "Finish signing in on OpenAI’s website, then come back here."
    static let modelTitle = "Choose a model"
    static let modelHeaderPlan = "Models your ChatGPT plan can use"
    static let modelTested = "Tested with Issa Reader"
    static let modelFooterPlan = "Larger models answer better and use more of your plan’s limit."
    static let makeDefaultTitle = "Make it my default"
    /// "ChatGPT" for a sign-in, the company for a key.
    static func makeDefaultSubtitle(_ name: String) -> String { "Start new questions with \(name)." }
    static let chatGPTConnect = "Connect ChatGPT"

    // MARK: - 13–18 Keys

    static func keyTitle(_ kind: ProviderKind) -> String { "\(kind.displayName) API key" }
    static func keyFactCost(_ kind: ProviderKind) -> String { "Billed to your \(kind.displayName) account, per question" }
    static let keyHeader = "Your key"
    static let keyField = "API key"
    static func keyPlaceholder(_ kind: ProviderKind) -> String { kind == .openAI ? "sk-proj-…" : "sk-ant-…" }
    static let keyPaste = "Paste"
    static let keyCheck = "Check Key"
    static func keyFooter(_ kind: ProviderKind) -> String {
        switch kind {
        case .openAI: "Create a key on the OpenAI platform, under API keys. It stays on this \(device)."
        case .anthropic: "Create a key in the Claude Console, under API keys. It stays on this \(device)."
        }
    }
    static let keyGetKey = "Get a key"
    static func keyGetKeyURL(_ kind: ProviderKind) -> URL {
        switch kind {
        case .openAI: URL(string: "https://platform.openai.com/api-keys")!
        case .anthropic: URL(string: "https://platform.claude.com/docs/en/get-api-key")!
        }
    }
    static let anthropicHowToGetKey = "How to get a key"
    static let modelHeaderKey = "Models your key can use"
    static let modelFooterKey = "Larger models answer better and cost more per question."
    static func keyConsent(_ kind: ProviderKind) -> String {
        "When you ask with this key, your question and the book up to where you are are sent to \(kind.displayName)."
    }
    static let keyAgree = "Agree and Add Key"

    // MARK: - 20–22 Manage

    static let manageSubtitleChatGPT = "Signed in with ChatGPT"
    static let manageSubtitleKey = "API key"
    static let manageUse = "Use in Ask AI"
    static let manageDefault = "Default"
    static let manageDefaultYes = "Yes"
    static let manageMakeDefault = "Make Default"
    static let manageMakeDefaultOff = "Turn it on first."
    static let manageAccount = "Account"
    static let manageKey = "Key"
    static let manageModel = "Model"
    static let manageHeader = "When you ask with it"
    static let manageSignOut = "Sign Out of ChatGPT"
    static let manageReplaceKey = "Replace Key"
    static let manageRemoveKey = "Remove Key"
    static var manageFooterSignIn: String { "Your sign-in stays on this \(device). It isn’t synced or backed up." }
    static var manageFooterKey: String { "Your key stays on this \(device). It isn’t synced or backed up." }
    static let signOutTitle = "Sign out of ChatGPT?"
    static let signOutBody = "Questions can’t be sent to OpenAI until you connect again."
    static let signOutConfirm = "Sign Out"
    /// Today's removal sentence, kept as it was.
    static func removeKeyBody(_ kind: ProviderKind) -> String {
        "Remove the \(kind.displayName) key from this \(device)? Questions can't be sent to \(kind.displayName) until you add one again."
    }

    // MARK: - 23–25 Search model

    static let searchTitle = "On-device search model"
    static func searchSubtitle(_ size: String) -> String { "\(size) · one-time download" }
    static let searchRecommended = "Recommended"
    static let searchFactPassages = "Finds the passages a question needs, for better answers"
    static var searchFactLeaves: String { "Runs on this \(device). Doesn’t change what can leave it." }
    static let searchFactTokens = "Can use fewer of your AI account’s tokens"
    static func searchDownload(_ size: String) -> String { "Download · \(size)" }
    static let searchHowItWorks = "How it works"
    static let searchPageTitle = "Search model"
    static let searchPage1 = "Prepares your books so Ask AI can find the passages a question needs."
    static let searchPage2 = "Better passages, better answers. Issa Reader recommends it."
    static var searchPage3: String { "Runs on this \(device). It doesn’t change what can leave it." }
    static let searchPage4 = "With your own AI account, it can use fewer tokens on long books."
    static let searchPageSize = "Size"
    static let searchPageSourceTitle = "One-time download"
    static let searchPageSource = "From Apple, or from Issa Reader’s GitHub releases."
    static func searchPageDownload(_ size: String) -> String { "Download (\(size))" }
    static let searchDownloading = "Downloading…"
    static let searchIndexing = "Indexing this book for search"
    static let searchReady = "Ready"
    static let searchRemove = "Remove"
    static let searchFailed = "Couldn’t download"
    static let searchTryAgain = "Try Again"
    /// Today's, for a device whose hardware the model is not used on.
    static var searchNotUsed: String { "Not used on this \(device)" }
    static let searchRemoveTitle = "Remove on-device search model?"
    static func searchRemoveConfirm(_ size: String) -> String { "Remove (\(size))" }
    static func searchRemoveBody(_ size: String) -> String {
        "Removing the model frees \(size) on this \(device). You can download it again later."
    }

    // MARK: - 26–27 The Ask sheet

    static let sheetAnswerWith = "Answer with"
    static let sheetMenuDefault = "Default"
    static let sheetMenuSettings = "Ask AI Settings…"
    static let sheetCaptionChatGPT = "Sent to OpenAI, using your ChatGPT plan"
    static func sheetCaptionKey(_ kind: ProviderKind) -> String { "Sent to \(kind.displayName), using your key" }
    static let nudgeTitle = "Want stronger answers?"
    static let nudgeBody = "Use your ChatGPT or Claude account."
    static let nudgeSetUp = "Set Up"
    static let nudgeClose = "Not now"
}
#endif
