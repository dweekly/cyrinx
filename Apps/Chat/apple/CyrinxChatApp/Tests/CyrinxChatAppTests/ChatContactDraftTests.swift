import CyrinxChatKit
import Testing

@testable import CyrinxChatApp

@Suite("Contact card form")
struct ChatContactDraftTests {
    @Test("empty fields are left out and pasted line breaks become spaces")
    func contact() {
        var draft = ChatContactDraft()
        #expect(draft.contact == nil)
        #expect(!draft.isTooLong)
        draft.name = " Ada\nLovelace "
        draft.email = "ada@example.com"
        draft.note = "  "
        #expect(draft.contact == ChatContact(name: "Ada Lovelace", emails: ["ada@example.com"]))
    }

    @Test("a value over the limit is reported, not cut")
    func tooLong() {
        var draft = ChatContactDraft()
        draft.name = "Ada"
        draft.note = String(repeating: "é", count: 128)
        #expect(draft.contact == nil)
        #expect(draft.isTooLong)
    }

    @Test("a hidden reordering control is shown, so the saved card matches the one on screen")
    func visibleCard() {
        let card = ChatDisplayText.visible(ChatContact(name: "a\u{202E}b", phones: ["1\u{200B}2"]))
        #expect(card == ChatContact(name: "a\\u{202E}b", phones: ["1\\u{200B}2"]))
    }

    @Test("a sent card gets its own row, with the card as its content")
    @MainActor
    func sentRow() async throws {
        let transport = CardTransport()
        let model = ChatModel(transport: transport, now: { 7 })
        let card = ChatContent.contact(ChatContact(name: "Ada"))
        await model.send(content: card)
        #expect(model.messages.map(\.content) == [card])
        #expect(model.messages.first?.status == .queued)
        #expect(model.composerError == nil)
    }
}

private final class CardTransport: ChatTransportClient {
    var events: AsyncStream<ChatEvent> { AsyncStream { $0.finish() } }
    func start() async throws {}
    func stop() async {}
    func connect(toPeer idHex: String) async throws {}
    func disconnect() async {}
    func send(content: ChatContent) async throws -> String { String(repeating: "ab", count: 16) }
    func cancelSend(messageIdHex: String) async {}
}
