import SwiftUI

/// Add a secret: project, key, value, optional note. A failed save keeps the draft.
/// Save sends once. There is no automatic retry.
struct CreateSecretView: View {
    @Bindable var model: AppModel
    let catalog: Catalog
    @FocusState private var focus: Field?

    private enum Field { case key, value, note }

    /// Hiding changes nothing that is sent, so it does not wait for the save.
    private var isValueHidden: Binding<Bool> {
        Binding(get: { model.draft.isValueHidden }, set: { model.draft.isValueHidden = $0 })
    }

    private func field<Value>(_ path: WritableKeyPath<Draft, Value>) -> Binding<Value> {
        Binding(get: { model.draft[keyPath: path] }, set: { model.changeDraft(path, to: $0) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // Not one switch for the section: Hide has to work while the save runs.
                    Group {
                        ProjectPicker(
                            model: model, catalog: catalog, place: .add, identifier: "draft-project", noneLabel: nil,
                            selection: field(\.projectID)
                        )
                        fieldError(for: [.missingProject, .unknownProject])

                        TextField("Key", text: field(\.key))
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .key)
                            .submitLabel(.next)
                            .onSubmit { focus = .value }
                            .accessibilityIdentifier("draft-key")
                        fieldError(for: [.emptyKey, .longKey])
                        sameSecretNotice
                    }
                    .frozen(model.isSaving, focus: $focus)

                    ValueField(
                        label: "Value", identifier: "draft-value", text: field(\.value),
                        isHidden: isValueHidden, isFrozen: model.isSaving,
                        isAskingToGenerate: $model.isAskingToGenerate, onCopy: model.copyTyped,
                        focus: $focus, field: .value
                    )
                    fieldError(for: [.emptyValue, .longValue])

                    TextField("Note (optional)", text: field(\.note), axis: .vertical)
                        .lineLimit(2...6)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .note)
                        .privacySensitive()
                        .accessibilityIdentifier("draft-note")
                        .frozen(model.isSaving, focus: $focus)
                    fieldError(for: [.longNote])
                }

                if let failure = model.draft.failure {
                    Section {
                        FailureMessage(failure: failure, context: .add)
                        Text("Your draft is kept. Nothing was saved.")
                            .font(.footnote)
                            .foregroundStyle(Color.hushSecondary)
                    }
                }
            }
            .hushListBackground()
            .modifier(ProjectNamingAlerts(model: model, place: .add))
            .navigationTitle("Add secret")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(model.isSaving || model.draft.hasTypedText)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DiscardButton(
                        hasTypedText: model.draft.hasTypedText, identifier: "draft-cancel", isAsking: $model.isAskingToDiscard
                    ) { model.cancelCreate() }
                        .disabled(model.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.isSaving ? "Saving" : "Save") { Task { await model.saveDraft() } }
                        .disabled(model.isSaving || model.isFormWaitingForProject)
                        .keyboardShortcut("s", modifiers: .command)
                        .accessibilityIdentifier("draft-save")
                }
            }
            .onAppear { focus = firstEmptyField }
        }
    }

    /// A form that comes back after a lock can have fields filled. The project comes before any typing.
    private var firstEmptyField: Field? {
        if model.draft.projectID == nil { return nil }
        if model.draft.key.isEmpty { return .key }
        return model.draft.value.isEmpty ? .value : nil
    }

    @ViewBuilder
    private var sameSecretNotice: some View {
        let same = model.draft.sameSecrets(in: catalog)
        if let first = same.first {
            VStack(alignment: .leading, spacing: 6) {
                Text("This project has \(same.count == 1 ? "a secret" : "\(same.count) secrets") with this key. Saving adds one more.")
                    .font(.footnote)
                    .foregroundStyle(Color.hushSecondary)
                    .accessibilityIdentifier("draft-same-key")
                if same.count == 1 {
                    Button("Edit that one instead") { Task { await model.editInstead(first) } }
                        .buttonStyle(.borderless)
                        .disabled(model.isDeleteOnTheWay(first.id))
                        .accessibilityIdentifier("draft-edit-instead")
                }
            }
        }
    }

    @ViewBuilder
    private func fieldError(for cases: Set<NewSecret.Invalid>) -> some View {
        if let invalid = model.draft.openProblem(in: catalog), cases.contains(invalid) {
            Text(invalid.message)
                .font(.footnote)
                .foregroundStyle(Color.hushDanger)
                .accessibilityIdentifier("draft-error")
        }
    }
}
