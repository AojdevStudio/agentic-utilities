import SwiftUI

/// The unlocked vault. Compact width is a search-first stack. Regular width is projects, secrets, and detail.
/// Both read the same selection, so a size class change keeps the open secret.
struct VaultView: View {
    @Bindable var model: AppModel
    let catalog: Catalog
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        Group {
            if sizeClass == .compact {
                NavigationStack(path: path) {
                    SecretListView(model: model, catalog: catalog, selectsInPlace: false)
                        .navigationDestination(for: SecretID.self) { id in
                            SecretDetailView(model: model, catalog: catalog, id: id)
                        }
                }
            } else {
                NavigationSplitView {
                    ProjectSidebar(model: model, catalog: catalog)
                } content: {
                    SecretListView(model: model, catalog: catalog, selectsInPlace: true)
                        .navigationSplitViewColumnWidth(min: 280, ideal: 340)
                } detail: {
                    NavigationStack {
                        if let id = model.selection {
                            SecretDetailView(model: model, catalog: catalog, id: id)
                        } else {
                            ContentUnavailableView("No secret selected", systemImage: "key")
                        }
                    }
                    // iOS hides the list when both columns do not fit at their minimum widths. These fit
                    // the narrowest regular width window, portrait on an open iPhone Duo.
                    .navigationSplitViewColumnWidth(min: 360, ideal: 480)
                }
            }
        }
        .sheet(item: $model.sheet, onDismiss: model.sheetClosed) { sheet in
            Group {
                switch sheet {
                case .create: CreateSecretView(model: model, catalog: catalog)
                case .edit: if let draft = model.edit { EditSecretView(model: model, catalog: catalog, draft: draft) }
                case .settings: SettingsView(model: model)
                }
            }
            .privacyCovered()
            .onAppear { model.isSheetOnScreen = true }
        }
        .modifier(ProjectNamingAlerts(model: model, place: .list))
        .sensoryFeedback(.success, trigger: model.copiedSecret) { _, copied in copied != nil }
        .modifier(VaultAlerts(model: model, catalog: catalog))
    }

    /// The compact stack path is the selection: empty, or the one open secret.
    private var path: Binding<[SecretID]> {
        Binding(
            get: { model.selection.map { [$0] } ?? [] },
            set: { model.selection = $0.last }
        )
    }
}

/// Regular width sidebar. Picks the project filter.
private struct ProjectSidebar: View {
    @Bindable var model: AppModel
    let catalog: Catalog

    private enum Item: Hashable {
        case all
        case project(ProjectID)
    }

    private var selection: Binding<Item?> {
        Binding(
            get: { model.projectFilter.map(Item.project) ?? .all },
            set: { item in
                switch item {
                case .project(let id): model.projectFilter = id
                case .all, nil: model.projectFilter = nil
                }
            }
        )
    }

    /// With its own colors. After a tap iOS writes in white, for a row that is filled with the accent.
    private func row(_ title: String, _ icon: String, _ item: Item) -> some View {
        Label {
            Text(title).foregroundStyle(Color(uiColor: .label))
        } icon: {
            Image(systemName: icon).foregroundStyle(Color.hushTint).accessibilityHidden(true)
        }
        .environment(\.backgroundProminence, .standard)
        .tag(item)
    }

    var body: some View {
        List(selection: selection) {
            row("All secrets", "tray.full", .all)
            ForEach(catalog.projects) { project in
                row(project.name, "folder", .project(project.id))
                    .accessibilityIdentifier("sidebar-project")
                    .contextMenu { RenameProjectButton(model: model, project: project) }
                    .swipeActions { RenameProjectButton(model: model, project: project).tint(.hushFill) }
            }
        }
        // Fills the row that was tapped last. A background of our own would bring up a square frame.
        .tint(.hushSelection)
        .navigationTitle("Hush")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { NewProjectButton(model: model) } }
    }
}
