import SwiftUI
import UIKit

/// Edits a secret value exactly as typed or pasted. A `SecureField` holds one line, so it flattens a
/// pasted key or certificate. This keeps line breaks, and turns off every automatic change to the text:
/// smart quotes, smart dashes, autocorrection, capitals, and inserted spaces.
struct ValueEditor: UIViewRepresentable {
    let label: String
    let identifier: String
    /// Another number makes SwiftUI compare the text again.
    var revision = 0
    @Binding var text: String
    /// Takes the text that the person copies or cuts. The normal clipboard keeps it after a lock.
    let onCopy: (String) -> Void

    private static let maxHeight: CGFloat = 220

    func makeUIView(context: Context) -> SecretTextView {
        let view = SecretTextView()
        view.onCopy = onCopy
        // A drag would carry the text into another app.
        view.textDragInteraction?.isEnabled = false
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 17, weight: .regular))
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.inlinePredictionType = .no
        view.writingToolsBehaviorIfAvailable()
        view.accessibilityLabel = label
        view.accessibilityIdentifier = identifier
        view.text = text
        return view
    }

    func updateUIView(_ view: SecretTextView, context: Context) {
        context.coordinator.text = $text
        view.onCopy = onCopy
        Self.show(text, in: view)
        view.isEditable = context.environment.isEnabled
    }

    /// `==` also calls two spellings of one accented letter equal, and the box must hold the exact one.
    static func show(_ text: String, in view: UITextView) {
        if !view.text.utf8.elementsEqual(text.utf8) { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SecretTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(height, Self.maxHeight))
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ view: UITextView) { text.wrappedValue = view.text }
    }
}

/// A text view for a secret. Its text leaves only through `onCopy`.
final class SecretTextView: UITextView {
    var onCopy: (String) -> Void = { _ in }

    private var selectedText: String? {
        selectedTextRange.flatMap { text(in: $0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    override func copy(_ sender: Any?) {
        if let selectedText { onCopy(selectedText) }
    }

    override func cut(_ sender: Any?) {
        guard isEditable, let selectedText else { return }
        onCopy(selectedText)
        deleteBackward()
    }

    /// Share, Look Up, Translate and the like would hand the text to something else.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let allowed = [
            #selector(UIResponderStandardEditActions.cut), #selector(UIResponderStandardEditActions.copy),
            #selector(UIResponderStandardEditActions.paste), #selector(UIResponderStandardEditActions.select),
            #selector(UIResponderStandardEditActions.selectAll), #selector(UIResponderStandardEditActions.delete),
        ]
        return allowed.contains(action) && super.canPerformAction(action, withSender: sender)
    }
}

private extension UITextView {
    /// Writing Tools could send the text to a model. A secret must not go there.
    func writingToolsBehaviorIfAvailable() {
        if #available(iOS 18.0, *) { writingToolsBehavior = .none }
    }
}

/// Third-party keyboards see every key press. Hush allows only the system keyboard.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier identifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool {
        identifier != .keyboard
    }
}
