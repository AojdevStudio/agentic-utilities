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

    private var projectName: String {
        detail.projectID.flatMap { catalog.project($0)?.name } ?? "No project"
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Key") {
                    Text(detail.key)
                        .font(.body.monospaced())
                        .foregroundStyle(Color.hushSecondary)
                        .accessibilityIdentifier("detail-key")
                }
                .contextMenu { copyMenu("Copy key", detail.key) }
                LabeledContent("Project") { Text(projectName).foregroundStyle(Color.hushSecondary) }
                LabeledContent("ID") {
                    Text(detail.id.fullText)
                        .font(.footnote.monospaced())
                        .foregroundStyle(Color.hushSecondary)
                        .accessibilityIdentifier("detail-id")
                }
                .contextMenu { copyMenu("Copy ID", detail.id.fullText) }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    valueHeader
                    valueText
                    if model.copiedSecret == detail.id {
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
                            Button { model.copyNote(detail.note) } label: { Label("Copy note", systemImage: "doc.on.doc") }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("copy-note")
                        }
                    }
                    if detail.note.isEmpty {
                        Text("No note").foregroundStyle(Color.hushSecondary)
                    } else {
                        Text(detail.note)
                            .textSelection(.enabled)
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
    }

    private func copyMenu(_ title: String, _ text: String) -> some View {
        Button { model.copyPlain(text) } label: { Label(title, systemImage: "doc.on.doc") }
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

    private var copyButton: some View {
        Button {
            model.copyValue()
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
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
