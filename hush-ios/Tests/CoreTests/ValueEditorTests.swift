import Testing
import UIKit
@testable import Hush

/// A copy from the value editor must follow the clipboard rules of the app, not the ones of iOS.
@MainActor struct ValueEditorTests {
    private final class Typed: NSObject, UITextViewDelegate {
        var text: String?
        func textViewDidChange(_ view: UITextView) { text = view.text }
    }

    private func editor(_ text: String, selecting range: NSRange) -> SecretTextView {
        let view = SecretTextView()
        view.text = text
        view.selectedRange = range
        return view
    }

    @Test func copyGoesOnlyToTheAppsOwnClipboard() {
        let general = UIPasteboard.general.changeCount
        var copied: [String] = []
        let view = editor("line one\nline two", selecting: NSRange(location: 0, length: 17))
        view.onCopy = { copied.append($0) }
        view.copy(nil)
        #expect(copied == ["line one\nline two"])
        #expect(view.text == "line one\nline two")
        #expect(UIPasteboard.general.changeCount == general, "the system clipboard got it too")
    }

    @Test func cutCopiesTheSelectionAndTellsTheForm() {
        let general = UIPasteboard.general.changeCount
        var copied: [String] = []
        let form = Typed()
        let view = editor("keep-secret", selecting: NSRange(location: 4, length: 7))
        view.delegate = form
        view.onCopy = { copied.append($0) }
        view.cut(nil)
        #expect(copied == ["-secret"])
        #expect(view.text == "keep")
        #expect(form.text == "keep")
        #expect(UIPasteboard.general.changeCount == general)
    }

    @Test func nothingIsCutWhileTheFormIsFrozenOrNothingIsSelected() {
        let view = editor("secret", selecting: NSRange(location: 0, length: 6))
        view.onCopy = { _ in Issue.record("nothing may be copied by a cut") }
        view.isEditable = false
        view.cut(nil)
        #expect(view.text == "secret")
        let empty = editor("secret", selecting: NSRange(location: 2, length: 0))
        empty.onCopy = { _ in Issue.record("nothing is selected") }
        empty.copy(nil)
    }

    @Test(arguments: ["_share:", "_lookup:", "_translate:", "_define:", "_searchWeb:", "_addShortcut:"])
    func noActionHandsTheTextToSomethingElse(name: String) {
        let view = editor("secret", selecting: NSRange(location: 0, length: 6))
        #expect(!view.canPerformAction(Selector((name)), withSender: nil))
    }

    @Test func aCopyFromTheEditorIsGoneAfterALock() {
        let pasteboard = UIPasteboard.withUniqueName()
        let store = VaultStore(credentials: FakeCredentialStore(), deviceAuthenticator: FakeDeviceAuthenticator(),
                               makeConnection: FakeBackend().factory)
        let model = AppModel(store: store, clipboard: Clipboard(pasteboard: pasteboard))
        model.copyTyped("typed value")
        #expect(pasteboard.string == "typed value")
        model.lock()
        #expect(!pasteboard.hasStrings)
    }

    /// Two spellings of one accented letter are equal for Swift and not for the server.
    @Test func theBoxTakesOverTheExactBytes() {
        let view = UITextView()
        view.text = "caf\u{e9}"
        ValueEditor.show("cafe\u{301}", in: view)
        #expect(Array(view.text.utf8) == Array("cafe\u{301}".utf8))
    }
}
