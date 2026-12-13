import AppKit
import Testing

@testable import Cascanto

// Exercise menu routing without bringing windows to the front.
private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    var popoverResponder: NSView?
    override var firstResponder: NSResponder? { popoverResponder ?? super.firstResponder }
    @objc func playback(_ sender: NSMenuItem) {}
}

@MainActor struct PlaybackShortcutTests {
    @Test func playbackKeysFollowDocumentFocus() throws {
        _ = NSApplication.shared
        let window = KeyWindow()
        let studio = StudioWindow(window: window)
        defer { studio.close() }
        let panel = KeyWindow()
        panel.contentView = NSView()
        let field = NSTextField(string: "Daybreak")
        window.contentView = field

        let shortcuts: [(Int, UInt16, NSEvent.ModifierFlags)] = [
            (NSLeftArrowFunctionKey, 123, []), (NSRightArrowFunctionKey, 124, []),
            (NSLeftArrowFunctionKey, 123, .shift), (NSRightArrowFunctionKey, 124, .shift),
            (32, 49, []),
        ]
        let menu = MainMenu()
        for (key, code, modifiers) in shortcuts {
            let character = String(UnicodeScalar(key)!)
            let item = menu.addItem(
                withTitle: "Playback", action: #selector(KeyWindow.playback), keyEquivalent: character)
            item.keyEquivalentModifierMask = modifiers
            item.target = window

            func event(in target: NSWindow) throws -> NSEvent {
                let flags = key == 32 ? modifiers : modifiers.union([.function, .numericPad])
                return try #require(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: target.windowNumber,
                        context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                        keyCode: code))
            }

            let shortcut = try event(in: window)
            #expect(menu.performKeyEquivalent(with: shortcut))
            #expect(try !menu.performKeyEquivalent(with: event(in: panel)))

            // Title-bar Rename keeps the document key while the popover owns the editor.
            window.popoverResponder = panel.contentView
            #expect(!menu.performKeyEquivalent(with: shortcut))
            window.popoverResponder = nil

            try #require(window.makeFirstResponder(field))
            try #require(window.firstResponder is NSText)
            #expect(!menu.performKeyEquivalent(with: shortcut))
            try #require(window.makeFirstResponder(nil))
            #expect(menu.performKeyEquivalent(with: shortcut))
        }
    }
}
