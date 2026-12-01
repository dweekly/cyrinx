import Testing

@testable import CyrinxChatApp

@Suite("ChatDisplayText: peer text shown, never interpreted")
struct ChatDisplayTextTests {
    @Test("ordinary text, line feeds, tabs and non-Latin scripts pass unchanged")
    func passThrough() {
        let text = "hello\n\tworld — привет 你好 مرحبا 👋 **not bold**"
        #expect(ChatDisplayText.visible(text) == text)
    }

    @Test("terminal escapes, C1 controls and bidi overrides become visible")
    func escapes() {
        #expect(ChatDisplayText.visible("\u{1B}[2J") == "\\u{001B}[2J")
        #expect(ChatDisplayText.visible("a\rb\u{7F}") == "a\\u{000D}b\\u{007F}")
        #expect(ChatDisplayText.visible("\u{9B}31m") == "\\u{009B}31m")
        #expect(ChatDisplayText.visible("x\u{202E}gnp.exe") == "x\\u{202E}gnp.exe")
        #expect(ChatDisplayText.visible("\u{2066}\u{200F}\u{061C}") == "\\u{2066}\\u{200F}\\u{061C}")
    }
}
