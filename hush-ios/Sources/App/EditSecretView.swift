import SwiftUI

/// Edit a secret. The stored value stays unless the person replaces it, and the form never shows it.
/// Save sends once. There is no automatic retry.
struct EditSecretView: View {
    @Bindable var model: AppModel
    let catalog: Catalog
    let draft: EditDraft
    @FocusState private var focus: Field?

    private enum Field { case key, value, note }

    /// The form closes by clearing the draft. Until the sheet is gone, it reads the last one.
    private func field<Value>(_ path: WritableKeyPath<EditDraft, Value>) -> Binding<Value> {
        Binding(get: { (model.edit ?? draft)[keyPath: path] }, set: { model.changeEdit(path, to: $0) })
    }

    /// Hide works while the form is frozen too. It changes nothing that is sent.
    private var isValueHidden: Binding<Bool> {
        Binding(get: { (model.edit ?? draft).isValueHidden }, set: { model.edit?.isValueHidden = $0 })
    }

    private var isReplacingValue: Bool { draft.newValue != nil }
    private var hasTypedText: Bool { draft.patch.hasTypedText }
    private var isFrozen: Bool { model.isEditFrozen }

    var body: some View {
        NavigationStack {
            Form {
                if draft.heldPatch != nil || (model.isCheckingEdit && draft.notice == nil) {
                    Section { heldView }
                } else if let notice = draft.notice {
                    Section { noticeView(notice) }
                }

                Section {
                    ProjectPicker(
                        model: model, catalog: catalog, place: .edit, identifier: "edit-project",
                        noneLabel: draft.originalProjectID == nil ? "No project" : nil, selection: field(\.projectID)
                    )
                    fieldError(for: [.missingProject, .unknownProject])

                    TextField("Key", text: field(\.key))
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .key)
                        .accessibilityIdentifier("edit-key")
                    fieldError(for: [.emptyKey, .longKey])
                    if !draft.sameSecrets(in: catalog).isEmpty {
                        Text("Another secret in this project has this key too.")
                            .font(.footnote)
                            .foregroundStyle(Color.hushSecondary)
                            .accessibilityIdentifier("edit-same-key")
                    }

                    TextField("Note (optional)", text: field(\.note), axis: .vertical)
                        .lineLimit(2...6)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .note)
                        .privacySensitive()
                        .accessibilityIdentifier("edit-note")
                    fieldError(for: [.longNote])
                }
                .frozen(isFrozen, focus: $focus)

                Section {
                    valueRows
                } footer: {
                    if isReplacingValue {
                        Text("Saving replaces the value. The old value cannot be brought back.").foregroundStyle(Color.hushSecondary)
                    } else {
                        Text("The value stays as it is.").foregroundStyle(Color.hushSecondary)
                    }
                }
            }
            .hushListBackground()
            .modifier(ProjectNamingAlerts(model: model, place: .edit))
            .navigationTitle("Edit secret")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(model.isSaving || hasTypedText)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DiscardButton(
                        hasTypedText: hasTypedText, identifier: "edit-cancel", question: "Throw away your changes?",
                        isAsking: $model.isAskingToDiscard
                    ) { model.cancelEdit() }
                        .disabled(model.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.isSaving ? "Saving" : "Save") { Task { await model.saveEdit() } }
                        .disabled(model.isSaving || model.isCheckingEdit || model.isFormWaitingForProject || !draft.canSave)
                        .keyboardShortcut("s", modifiers: .command)
                        .accessibilityIdentifier("edit-save")
                }
            }
        }
    }

    @ViewBuilder
    private var valueRows: some View {
        if isReplacingValue {
            ValueField(label: "New value", identifier: "edit-value", text: Binding(
                get: { (model.edit ?? draft).newValue ?? "" },
                set: { text in if model.edit?.newValue != nil { model.changeEdit(\.newValue, to: text) } }
            ), isHidden: isValueHidden, isFrozen: isFrozen,
                isAskingToGenerate: $model.isAskingToGenerate, onCopy: model.copyTyped,
                focus: $focus, field: .value)
            fieldError(for: [.emptyValue, .longValue])
            Button("Keep the current value") {
                model.changeEdit(\.newValue, to: nil)
                model.changeEdit(\.invalid, to: nil)
            }
            .disabled(isFrozen)
            .accessibilityIdentifier("edit-keep-value")
        } else {
            Button("Replace value") {
                model.changeEdit(\.newValue, to: "")
                if !model.isEditFrozen { focus = .value }
            }
            .disabled(isFrozen)
            .accessibilityIdentifier("edit-replace-value")
        }
    }

    /// After an unlock the form shows the typed text at once and gets the secret behind it.
    @ViewBuilder
    private var heldView: some View {
        if case .failure(let failure) = draft.notice {
            FailureMessage(failure: failure, context: .vault)
            Text("Your changes are still here. Hush has to read the secret before you can save them.")
                .font(.footnote)
                .foregroundStyle(Color.hushSecondary)
            Button("Try again") { Task { await model.readHeldEdit() } }
                .accessibilityIdentifier("edit-read-again")
        } else {
            HStack(spacing: 10) {
                ProgressView()
                Text("Getting the newest version").foregroundStyle(Color.hushSecondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func noticeView(_ notice: EditNotice) -> some View {
        switch notice {
        case .failure(let failure):
            FailureMessage(failure: failure, context: .vault)
            Text(failure == .missing
                ? "Your changes are still here, so you can copy them."
                : "Your changes are still here. Nothing was saved.")
                .font(.footnote)
                .foregroundStyle(Color.hushSecondary)
        case .newerVersion:
            note(
                "This secret changed in Bitwarden while you were editing. Nothing was saved.",
                "What you changed is still here, and the rest shows the newest version. Check it, then save."
            )
        case .otherThanChosen:
            note(
                "This secret was renamed or moved since the list was loaded.",
                "Check the key and the project. If it is the right one, save."
            )
        case .unconfirmed:
            note("Hush could not confirm the save.", "It may have gone through. Check before you change anything else.")
            Button(model.isCheckingEdit ? "Checking" : "Check now") { Task { await model.checkUnconfirmedEdit() } }
                .disabled(model.isCheckingEdit)
                .accessibilityIdentifier("edit-check")
            if let failure = draft.checkFailure { FailureMessage(failure: failure, context: .vault) }
        case .notSaved:
            note("Bitwarden still has the old version.", "Your changes are here. You can save them again.")
        }
    }

    private func note(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.circle")
            Text(detail)
                .font(.footnote)
                .foregroundStyle(Color.hushSecondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("edit-notice")
    }

    @ViewBuilder
    private func fieldError(for cases: Set<NewSecret.Invalid>) -> some View {
        if let invalid = draft.openProblem(in: catalog), cases.contains(invalid) {
            Text(invalid.message)
                .font(.footnote)
                .foregroundStyle(Color.hushDanger)
                .accessibilityIdentifier("edit-error")
        }
    }
}

/// The delete question, and the answer when a delete or a copy from the list did not go through. Attached once, above both layouts.
struct VaultAlerts: ViewModifier {
    @Bindable var model: AppModel
    let catalog: Catalog

    func body(content: Content) -> some View {
        content
            .alert(
                "Delete \(model.deleteTarget?.key ?? "secret")?",
                isPresented: Binding(get: { model.deleteTarget != nil }, set: { if !$0 { model.deleteTarget = nil } }),
                presenting: model.deleteTarget
            ) { secret in
                Button("Delete", role: .destructive) { Task { await model.delete(secret) } }
                    .accessibilityIdentifier("delete-confirm")
                Button("Cancel", role: .cancel) {}
            } message: { secret in
                Text("""
                \(place(of: secret)) Apps that use it will stop getting it.

                Bitwarden keeps it in the trash for 30 days. Until then, an organization owner or admin can restore it in the Bitwarden web app. Hush cannot.
                """)
            }
            .alert(item: $model.visibleCopyProblem) { problem in
                Alert(
                    title: Text("\(problem.secret.key) was not copied"),
                    message: Text(problem.failure.message(in: .vault)),
                    dismissButton: .cancel(Text("OK"))
                )
            }
            .alert(item: $model.visibleDeleteProblem) { problem in
                if let failure = problem.failure {
                    Alert(
                        title: Text("\(problem.secret.key) was not deleted"),
                        message: Text(failure.message(in: .vault)),
                        dismissButton: .cancel(Text("OK"))
                    )
                } else {
                    Alert(
                        title: Text("Hush could not confirm the delete"),
                        message: Text("\(problem.secret.key) may or may not be deleted. Refresh to see if it is still there."),
                        primaryButton: .default(Text("Refresh")) { Task { await model.refresh() } },
                        secondaryButton: .cancel(Text("Not now"))
                    )
                }
            }
    }

    private func place(of secret: SecretSummary) -> String {
        // Two secrets can share a key and a project. The list tells them apart by this ID.
        let isShared = catalog.secrets.contains { $0.key == secret.key && $0.id != secret.id }
        let id = isShared ? " Its ID starts with \(secret.id.shortText)." : ""
        guard let name = secret.projectIDs.first.flatMap({ catalog.project($0)?.name }) else {
            return "It is not in a project.\(id)"
        }
        return "It is in the project \(name).\(id)"
    }
}
