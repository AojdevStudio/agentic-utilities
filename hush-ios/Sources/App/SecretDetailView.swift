import SwiftUI

/// One secret, fetched when opened. The value stays masked until revealed. Copy is local to this
/// device and expires after 30 seconds.
struct SecretDetailView: View {
    @Bindable var model: AppModel
    let catalog: Catalog
    let id: SecretID

    var body: some View {
        content
            .hushListBackground()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: id) { await model.loadDetail(id) }
            .refreshable { await model.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.togglePin(id) } label: { PinLabel(isPinned: model.isPinned(id)) }
                        .accessibilityIdentifier("pin-button")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { model.beginEdit(id) }
                        .disabled(!isLoaded || model.isDeleting)
                        .keyboardShortcut("e", modifiers: .command)
                        .accessibilityIdentifier("edit-button")
                }
            }
    }

    private var isLoaded: Bool {
        if case .loaded(let detail) = model.detail { detail.id == id } else { false }
    }

    private var title: String {
        if case .loaded(let detail) = model.detail, detail.id == id { return detail.key }
        return catalog.secrets.first { $0.id == id }?.key ?? "Secret"
    }

    @ViewBuilder
    private var content: some View {
        switch model.detail {
        case .loaded(let detail) where detail.id == id:
            DetailFields(model: model, catalog: catalog, detail: detail)
        case .failed(let failedID, let failure) where failedID == id:
            List {
                FailureMessage(failure: failure, context: .vault)
                Button("Try again") { Task { await model.retryDetail() } }
            }
        default:
            List {
                Text("Loading")
                    .foregroundStyle(Color.hushSecondary)
                    .accessibilityIdentifier("detail-loading")
            }
        }
    }
}

private struct DetailFields: View {
    @Bindable var model: AppModel
    let catalog: Catalog
    let detail: SecretDetail

    private enum Copied { case key, id, note }
    /// What was copied a moment ago. Its label says so for two seconds.
    @State private var justCopied: Copied?

    private var projectName: String {
        detail.projectID.flatMap { catalog.project($0)?.name } ?? "No project"
    }

    var body: some View {
        List {
            Section {
                LabeledContent(justCopied == .key ? "Copied" : "Key") {
                    Text(detail.key)
                        .font(.body.monospaced())
                        // Not a language, so iOS puts no hyphen into a long key.
                        .typesettingLanguage(.init(languageCode: .init("zxx")))
                        .foregroundStyle(Color.hushSecondary)
                        .accessibilityIdentifier("detail-key")
                }
                .contextMenu { copyMenu("Copy key", detail.key, .key) }
                LabeledContent("Project") { Text(projectName).foregroundStyle(Color.hushSecondary) }
                LabeledContent(justCopied == .id ? "Copied" : "ID") {
                    Text(detail.id.fullText)
                        .font(.footnote.monospaced())
                        .foregroundStyle(Color.hushSecondary)
                        .accessibilityIdentifier("detail-id")
                }
                .contextMenu { copyMenu("Copy ID", detail.id.fullText, .id) }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    valueHeader
                    valueText
                    if isCopied {
                        Text("Copied. Clears in 30 seconds.")
                            .font(.footnote)
                            .foregroundStyle(Color.hushSecondary)
                            .accessibilityIdentifier("copied-status")
                    }
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Note")
                        Spacer()
                        if !detail.note.isEmpty {
                            Button { model.copyNote(detail.note); justCopied = .note } label: {
                                Label(justCopied == .note ? "Copied note" : "Copy note", systemImage: justCopied == .note ? "checkmark" : "doc.on.doc")
                            }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("copy-note")
                        }
                    }
                    if detail.note.isEmpty {
                        Text("No note").foregroundStyle(Color.hushSecondary)
                    } else {
                        // No text selection: its Copy would leave the note on the clipboard for good.
                        Text(detail.note)
                            .privacySensitive()
                            .accessibilityIdentifier("detail-note")
                    }
                }
            }

            Section {
                Button(model.isDeleting ? "Deleting" : "Delete secret", role: .destructive) { model.askToDelete(detail.id) }
                    .foregroundStyle(model.isDeleting ? Color.hushSecondary : Color.hushDanger)
                    .disabled(model.isDeleting)
                    .accessibilityIdentifier("delete-button")
            }
        }
        .task(id: justCopied) {
            guard justCopied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { justCopied = nil }
        }
    }

    private func copyMenu(_ title: String, _ text: String, _ what: Copied) -> some View {
        Button { model.copyPlain(text); justCopied = what } label: { Label(title, systemImage: "doc.on.doc") }
    }

    /// One line when it fits. Narrow columns and large text sizes stack the actions below the label.
    private var valueHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text("Value")
                Spacer()
                HStack(spacing: 20) { revealButton; copyButton }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Value")
                HStack(spacing: 20) { revealButton; copyButton }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Value")
                revealButton
                copyButton
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.titleAndIcon)
    }

    private var revealButton: some View {
        Button {
            model.isRevealed.toggle()
        } label: {
            Label(model.isRevealed ? "Hide" : "Reveal", systemImage: model.isRevealed ? "eye.slash" : "eye")
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .accessibilityIdentifier("reveal-button")
    }

    private var isCopied: Bool { model.copiedSecret == detail.id }

    private var copyButton: some View {
        Button {
            model.copyValue()
        } label: {
            // Below a long value the line with "Copied" can be out of sight, so the button says it too.
            Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
        }
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .accessibilityIdentifier("copy-button")
    }

    /// The masked form never contains the value, not even its length.
    @ViewBuilder
    private var valueText: some View {
        if model.isRevealed {
            Text(detail.value)
                .font(.body.monospaced())
                .textSelection(.disabled)
                .privacySensitive()
                .accessibilityIdentifier("detail-value")
        } else {
            Text(verbatim: "••••••••••••")
                .font(.body.monospaced())
                .accessibilityLabel("Value hidden")
                .accessibilityIdentifier("detail-value-masked")
        }
    }
}
