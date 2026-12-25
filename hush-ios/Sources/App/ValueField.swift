import SwiftUI

/// The box for a secret value, with its tools below it: paste, generate, and hide.
/// The text shows while it is typed, so a wrong paste is seen before it is saved.
struct ValueField<Field: Hashable>: View {
    let label: String
    let identifier: String
    @Binding var text: String
    /// Lives with the typed text, so a hidden value is still hidden when the form comes back after a lock.
    @Binding var isHidden: Bool
    /// True while the value may not change. Hide still works then.
    var isFrozen = false
    /// Lives in the model, so Save and other questions wait for it.
    @Binding var isAskingToGenerate: Bool
    /// Takes copied and cut text. See `ValueEditor`.
    let onCopy: (String) -> Void
    let focus: FocusState<Field?>.Binding
    let field: Field

    /// Set while the person is choosing a generated value.
    @State private var recipe: ValueRecipe?
    /// Counts pastes. SwiftUI skips an update when the new text equals the old one by `==`, although its
    /// bytes can differ.
    @State private var pastes = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(label).font(.footnote).foregroundStyle(Color.hushSecondary).accessibilityHidden(true)
            if isHidden {
                Text(hiddenSummary)
                    .foregroundStyle(Color.hushSecondary)
                    .accessibilityIdentifier("\(identifier)-hidden")
            } else {
                // Typing ends the generated value, so its controls cannot overwrite typed text.
                ValueEditor(label: label, identifier: identifier, revision: pastes, text: Binding(
                    get: { text },
                    set: { recipe = nil; text = $0 }
                ), onCopy: onCopy)
                    .focused(focus, equals: field)
                    .frozen(isFrozen, focus: focus)
                    .privacySensitive()
                    .frame(minHeight: 24, alignment: .top)
                    .padding(10)
                    .background(.fill.tertiary, in: .rect(cornerRadius: 10))
                    .contentShape(.rect)
                    // In a form row a tap does not always reach the text view, so the box asks for the focus.
                    .simultaneousGesture(TapGesture().onEnded {
                        if !isFrozen, focus.wrappedValue != field { focus.wrappedValue = field }
                    })
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { tools }
                VStack(alignment: .leading, spacing: 10) { tools }
            }
        }
        // On the whole box: the tools exist twice, and only one of them is on screen.
        .confirmationDialog("Replace what is in the box?", isPresented: $isAskingToGenerate, titleVisibility: .visible) {
            Button("Replace it", role: .destructive) { generate(ValueRecipe()) }
                .accessibilityIdentifier("generate-confirm")
            Button("Keep it", role: .cancel) {}
        }
        if let recipe { generator(recipe).disabled(isFrozen) }
        if !isFrozen, let clean = ValueText.withoutStrayEnds(text) {
            VStack(alignment: .leading, spacing: 6) {
                Text("This value starts or ends with a space or a line break.")
                    .font(.footnote)
                    .foregroundStyle(Color.hushSecondary)
                Button("Remove it") { text = clean }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("\(identifier)-clean")
            }
        }
    }

    @ViewBuilder
    private var tools: some View {
        // The system button pastes without the "Allow Paste" question.
        PasteButton(payloadType: String.self) { copied in
            // The text can arrive after the save left.
            guard !isFrozen, let first = copied.first else { return }
            recipe = nil
            text = first
            pastes += 1
        }
        .buttonBorderShape(.capsule)
        .labelStyle(.titleOnly)
        .tint(.hushFill)
        .disabled(isFrozen)
        .accessibilityIdentifier("\(identifier)-paste")
        Button("Generate") {
            // Typed or pasted text cannot be brought back.
            if recipe == nil, !text.isEmpty { isAskingToGenerate = true } else { generate(recipe ?? ValueRecipe()) }
        }
        .hushQuietButton()
        .disabled(isFrozen)
        .accessibilityIdentifier("\(identifier)-generate")
        Button(isHidden ? "Show" : "Hide") { isHidden.toggle() }
            .hushQuietButton()
            .disabled(text.isEmpty && !isHidden)
            .accessibilityIdentifier("\(identifier)-hide")
    }

    @ViewBuilder
    private func generator(_ current: ValueRecipe) -> some View {
        Stepper(
            "Length \(current.length)",
            value: Binding(get: { current.length }, set: { generate(ValueRecipe(length: $0, hasSymbols: current.hasSymbols)) }),
            in: ValueRecipe.lengths,
            step: 4
        )
        .accessibilityIdentifier("\(identifier)-length")
        Toggle("Symbols", isOn: Binding(
            get: { current.hasSymbols },
            set: { generate(ValueRecipe(length: current.length, hasSymbols: $0)) }
        ))
        .accessibilityIdentifier("\(identifier)-symbols")
    }

    private var hiddenSummary: String {
        let size = ValueText.size(of: text)
        let characters = "\(size.characters) \(size.characters == 1 ? "character" : "characters")"
        return size.lines > 1 ? "Hidden, \(characters) on \(size.lines) lines" : "Hidden, \(characters)"
    }

    private func generate(_ next: ValueRecipe) {
        guard !isFrozen else { return }
        // On an iPhone the keyboard would cover the length and the symbols.
        focus.wrappedValue = nil
        recipe = next
        text = next.makeValue()
    }
}

/// Cancel for a form. It asks before it throws typed text away.
struct DiscardButton: View {
    let hasTypedText: Bool
    let identifier: String
    var question: LocalizedStringKey = "Throw away what you typed?"
    @Binding var isAsking: Bool
    let discard: () -> Void

    var body: some View {
        Button("Cancel") {
            if hasTypedText { isAsking = true } else { discard() }
        }
        .accessibilityIdentifier(identifier)
        .confirmationDialog(question, isPresented: $isAsking, titleVisibility: .visible) {
            Button("Throw away", role: .destructive, action: discard)
                .accessibilityIdentifier("discard-confirm")
            Button("Keep editing", role: .cancel) {}
        }
    }
}
