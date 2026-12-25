import SwiftUI

/// Searchable secret metadata. Rows are keyed by secret ID, so two secrets with the same key
/// stay two rows and each opens its own detail.
struct SecretListView: View {
    @Bindable var model: AppModel
    let catalog: Catalog
    /// iPad selects rows in place for the detail column. iPhone pushes the detail.
    let selectsInPlace: Bool
    @State private var isSearching = false

    /// A filter whose project vanished after a refresh falls back to all projects.
    private var filter: ProjectID? {
        model.projectFilter.flatMap { catalog.project($0)?.id }
    }

    private var title: String {
        filter.flatMap { catalog.project($0)?.name } ?? (selectsInPlace ? "All secrets" : "Secrets")
    }

    var body: some View {
        let rows = catalog.matching(query: model.query, project: filter)
        let sharedKeys = Self.sharedKeys(in: catalog)
        list(rows: rows, sharedKeys: sharedKeys)
            .listStyle(.plain)
            .hushListBackground()
            .overlay { emptyState(rows: rows) }
            .navigationTitle(title)
            .searchable(
                text: $model.query,
                isPresented: $isSearching,
                // Always in sight. A search box that scrolls away is hard to find again.
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search secrets"
            )
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .refreshable { await model.refresh() }
            .background {
                Button("Search secrets") { isSearching = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .toolbar { toolbar(count: rows.count) }
    }

    @ViewBuilder
    private func list(rows: [SecretSummary], sharedKeys: Set<String>) -> some View {
        if selectsInPlace {
            // The tint of the list fills the selected row. A background of our own brings up a square frame.
            List(selection: $model.selection) { sections(rows: rows, sharedKeys: sharedKeys).tint(.hushTint) }
                .tint(.hushSelection)
        } else {
            List { sections(rows: rows, sharedKeys: sharedKeys) }
        }
    }

    @ViewBuilder
    private func sections(rows: [SecretSummary], sharedKeys: Set<String>) -> some View {
        if let attempt = model.store.pendingCreate {
            PendingCreateSection(model: model, catalog: catalog, attempt: attempt)
        }
        if let failure = model.vaultFailure {
            Section { FailureMessage(failure: failure, context: .vault) }
        }
        let pinned = rows.filter { model.isPinned($0.id) }
        if pinned.isEmpty {
            Section { rowList(rows, sharedKeys: sharedKeys) }
        } else {
            Section { rowList(pinned, sharedKeys: sharedKeys) } header: { header("Pinned") }
            let others = rows.filter { !model.isPinned($0.id) }
            if !others.isEmpty {
                Section { rowList(others, sharedKeys: sharedKeys) } header: { header("Other secrets") }
            }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title).foregroundStyle(Color.hushSecondary)
    }

    private func rowList(_ rows: [SecretSummary], sharedKeys: Set<String>) -> some View {
        ForEach(rows) { secret in
            let row = HStack(spacing: 12) {
                SecretRow(secret: secret, catalog: catalog, showsID: sharedKeys.contains(secret.key))
                    .frame(maxWidth: .infinity, alignment: .leading)
                CopyRowButton(model: model, secret: secret)
            }
            Group {
                if selectsInPlace {
                    row.tag(secret.id)
                        .environment(\.backgroundProminence, .standard)
                } else {
                    // The copy button takes the place of the arrow.
                    NavigationLink(value: secret.id) { row }.navigationLinkIndicatorVisibility(.hidden)
                }
            }
            .swipeActions(edge: .leading) { pinButton(secret).tint(.hushFill) }
            .swipeActions(edge: .trailing) {
                // No destructive role: it removes the row before the question is answered.
                deleteButton(secret).tint(.hushDangerFill)
                editButton(secret).tint(.hushFill)
            }
            .contextMenu {
                Button { Task { await model.copyValue(of: secret.id) } } label: { Label("Copy value", systemImage: "doc.on.doc") }
                Button { model.copyPlain(secret.key) } label: { Label("Copy key", systemImage: "textformat") }
                pinButton(secret)
                Divider()
                editButton(secret)
                deleteButton(secret, role: .destructive)
            }
        }
    }

    private func pinButton(_ secret: SecretSummary) -> some View {
        Button { model.togglePin(secret.id) } label: { PinLabel(isPinned: model.isPinned(secret.id)) }
    }

    private func editButton(_ secret: SecretSummary) -> some View {
        Button { model.beginEdit(secret.id) } label: { Label("Edit", systemImage: "pencil") }
            .disabled(model.isDeleting)
    }

    private func deleteButton(_ secret: SecretSummary, role: ButtonRole? = nil) -> some View {
        Button(role: role) { model.askToDelete(secret.id) } label: { Label("Delete", systemImage: "trash") }
            .disabled(model.isDeleting)
    }

    @ViewBuilder
    private func emptyState(rows: [SecretSummary]) -> some View {
        if rows.isEmpty {
            if !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let name = filter.flatMap({ catalog.project($0)?.name }) {
                    let message = nothingInProject(name, elsewhere: catalog.matching(query: model.query, project: nil).count)
                    // At the largest text it is taller than what the keyboard leaves.
                    ViewThatFits(in: .vertical) { message; ScrollView { message } }
                } else {
                    ContentUnavailableView.search(text: model.query)
                }
            } else if model.store.pendingCreate != nil {
                // The rows about the unknown add need the room.
                EmptyView()
            } else if catalog.projects.isEmpty {
                ContentUnavailableView {
                    Label("No projects", systemImage: "folder")
                } description: {
                    Text("Your access token cannot open any project yet. In Bitwarden, give its machine account access to one, then refresh. Or make a new project here.")
                } actions: {
                    Button("Refresh") { Task { await model.refresh() } }.hushFilledButton()
                        .disabled(model.isRefreshing)
                    NewProjectButton(model: model)
                }
            } else {
                ContentUnavailableView {
                    Label("No secrets", systemImage: "key")
                } actions: {
                    Button("Add secret") { model.openCreate() }.hushFilledButton()
                }
            }
        }
    }

    /// While you search, an iPhone hides the title with the project, so the empty list names it.
    private func nothingInProject(_ name: String, elsewhere: Int) -> some View {
        ContentUnavailableView {
            Label("Nothing in \(name)", systemImage: "magnifyingglass")
        } description: {
            if elsewhere == 0 {
                Text("The other projects do not have it either. Check the spelling.")
            } else {
                Text("^[\(elsewhere) secret](inflect: true) in other projects.")
            }
        } actions: {
            if elsewhere > 0 {
                Button("Search all projects") { model.projectFilter = nil }.hushFilledButton()
                    .accessibilityIdentifier("search-all-projects")
            }
        }
    }

    @ToolbarContentBuilder
    private func toolbar(count: Int) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { model.lock() } label: { Label("Lock", systemImage: "lock") }
                .keyboardShortcut("l", modifiers: .command)
                .accessibilityIdentifier("lock-button")
        }
        if !selectsInPlace {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Project", selection: $model.projectFilter) {
                        Text("All projects").tag(ProjectID?.none)
                        ForEach(catalog.projects) { project in
                            Text(project.name).tag(Optional(project.id))
                        }
                    }
                    Divider()
                    if let id = filter, let project = catalog.project(id) {
                        RenameProjectButton(model: model, project: project)
                    } else if !catalog.projects.isEmpty {
                        Menu {
                            ForEach(catalog.projects) { RenameProjectButton(model: model, project: $0) }
                        } label: { Label("Rename a project", systemImage: "pencil") }
                    }
                    NewProjectButton(model: model)
                } label: {
                    Label("Project", systemImage: filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityIdentifier("project-filter")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { model.openCreate() } label: { Label("Add secret", systemImage: "plus") }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(model.store.pendingCreate != nil || model.isDeleting)
                .accessibilityIdentifier("add-button")
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Button { model.openSettings() } label: { Label("Settings", systemImage: "gearshape") }
                .keyboardShortcut(",", modifiers: .command)
                .accessibilityIdentifier("settings-button")
            Spacer()
            Text(status(count: count))
                .font(.footnote)
                .foregroundStyle(Color.hushSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("list-status")
            Spacer()
            Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.isRefreshing)
                .accessibilityIdentifier("refresh-button")
        }
    }

    private func status(count: Int) -> LocalizedStringKey {
        if model.isRefreshing { return "Refreshing" }
        if model.sentProject != nil { return "Saving project" }
        if model.copiedSecret != nil { return "Copied for 30 seconds" }
        return "^[\(count) secret](inflect: true)"
    }

    private static func sharedKeys(in catalog: Catalog) -> Set<String> {
        var seen = Set<String>()
        var shared = Set<String>()
        for secret in catalog.secrets where !seen.insert(secret.key).inserted {
            shared.insert(secret.key)
        }
        return shared
    }
}

struct NewProjectButton: View {
    let model: AppModel
    var body: some View {
        Button { model.nameProject(ProjectNaming(place: .list)) } label: { Label("New project", systemImage: "folder.badge.plus") }
            .disabled(model.isProjectBusy)
            .accessibilityIdentifier("new-project")
    }
}

struct RenameProjectButton: View {
    let model: AppModel
    let project: Project
    /// A swipe action has room for one word.
    var title: LocalizedStringKey?
    var body: some View {
        Button { model.nameProject(ProjectNaming(place: .list, id: project.id, name: project.name)) } label: {
            Label(title ?? "Rename \(project.name)", systemImage: "pencil")
        }
        .disabled(model.isProjectBusy)
    }
}

struct PinLabel: View {
    let isPinned: Bool
    var body: some View { Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin") }
}

/// Copies the value of a row with one tap. A check mark shows for as long as the value can be pasted.
private struct CopyRowButton: View {
    let model: AppModel
    let secret: SecretSummary

    var body: some View {
        Button { Task { await model.copyValue(of: secret.id) } } label: {
            Group {
                if model.copying == secret.id {
                    ProgressView()
                } else {
                    Image(systemName: model.copiedSecret == secret.id ? "checkmark" : "doc.on.doc")
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(model.copiedSecret == secret.id ? "Copied \(secret.key)" : "Copy value of \(secret.key)")
        .accessibilityIdentifier("row-copy")
    }
}

/// One secret's metadata: key, projects, and a short ID when another secret has the same key.
struct SecretRow: View {
    let secret: SecretSummary
    let catalog: Catalog
    let showsID: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var projects: String {
        let names = secret.projectIDs.compactMap { catalog.project($0)?.name }
        return names.isEmpty ? "No project" : names.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(secret.key)
                .font(.body.monospaced())
                // Not `.primary`: a selected row turns that white.
                .foregroundStyle(Color(uiColor: .label))
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.middle)
            HStack(spacing: 8) {
                Text(projects)
                if showsID {
                    Text(secret.id.shortText)
                        .monospaced()
                        .accessibilityLabel("ID \(secret.id.shortText)")
                }
            }
            .font(.footnote)
            .foregroundStyle(Color.hushSecondary)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("secret-row")
    }
}

extension SecretID {
    /// First eight hex digits. Enough to tell two same-key secrets apart on screen.
    var shortText: String { String(rawValue.uuidString.prefix(8)).lowercased() }
    var fullText: String { rawValue.uuidString.lowercased() }
}
