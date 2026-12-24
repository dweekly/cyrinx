/// Accessibility identifiers for the chat sample's UI (landing in
/// C3-29/C3-30). String values shared verbatim (byte-identical) with
/// Kotlin's `ChatTestTags` object -- Apps/Chat/CONTRACT.md §5's registry
/// table, which is the authority for both the constant names and their
/// string values. `Apps/Chat/android/chatkit/src/main/kotlin/com/dweekly/
/// cyrinx/chat/ChatTestTags.kt` is the Kotlin twin; names here are kept
/// parallel to it (`peerList` <-> `PEER_LIST`, etc.) modulo each language's
/// own naming convention.
///
/// A non-instantiable namespace enum (no cases), the idiomatic Swift
/// equivalent of Kotlin's `object` -- CONTRACT.md §5 itself names this
/// exact shape: "Swift: `enum ChatAccessibilityID`. Kotlin: `object
/// ChatTestTags`."
public enum ChatAccessibilityID {
    public static let peerList = "chat.peerList"
    public static let peerRow = "chat.peerRow"
    public static let connectButton = "chat.connectButton"
    public static let connectionBanner = "chat.connectionBanner"
    public static let linkBudgetBadge = "chat.linkBudgetBadge"
    public static let messageList = "chat.messageList"
    public static let messageRow = "chat.messageRow"
    public static let messageStatus = "chat.messageStatus"
    public static let composerField = "chat.composerField"
    public static let sendButton = "chat.sendButton"
    public static let diagnosticsButton = "chat.diagnosticsButton"
    public static let unauthenticatedNotice = "chat.unauthenticatedNotice"
    public static let errorBanner = "chat.errorBanner"
    /// The C3-29 sequence amendment's `messageGap` caption row (CONTRACT.md
    /// §1.7/§2's "Gap surfacing (pinned)"): "Messages missing: sequences
    /// X-Y," rendered inline in the message list, not folded into
    /// `messageRow` above -- it carries no `ChatMessage`, so it needs its
    /// own identifier for VoiceOver/XCUITest to find it independently.
    public static let messageGapNotice = "chat.messageGapNotice"
    /// Contact cards: the composer's button, the form's name field and Send, a card in the message
    /// list, and the button on a received card that hands it to the system's contact screen.
    public static let contactButton = "chat.contactButton"
    public static let contactNameField = "chat.contactNameField"
    public static let contactSendButton = "chat.contactSendButton"
    public static let contactCard = "chat.contactCard"
    public static let contactSaveButton = "chat.contactSaveButton"
    /// Pictures: the composer's button, a picture in the message list, what is said about it, and the
    /// buttons that stop it or go on with it.
    public static let pictureButton = "chat.pictureButton"
    public static let pictureRow = "chat.pictureRow"
    public static let pictureStatus = "chat.pictureStatus"
    public static let pictureStopButton = "chat.pictureStopButton"
    public static let pictureContinueButton = "chat.pictureContinueButton"
}

/// Launch/instrumentation argument keys. Apps/Chat/CONTRACT.md §5. Apple:
/// process launch arguments, e.g. `-chat.scenario happyPair`. Mirrors
/// Kotlin's `ChatLaunchArgs` object (same source file as `ChatTestTags` on
/// that platform), which uses instrumentation args / `Intent` extras with
/// these identical keys, e.g. `am instrument ... -e chat.scenario
/// happyPair`.
public enum ChatLaunchArgs {
    /// `String`, one of the six scenario names in CONTRACT.md §3.
    public static let scenario = "chat.scenario"
    /// `UInt64` decimal seed for the scenario's PRNG (CONTRACT.md §2).
    public static let seed = "chat.seed"
    /// `Bool`, default `true`. `false` selects the live SDK adapter -- not
    /// available until C3-31; default stays `true` through C3-28-C3-30.
    public static let simulated = "chat.simulated"
}
