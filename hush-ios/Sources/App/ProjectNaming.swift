import SwiftUI

/// The question for a project name. `id` is nil for a new project.
struct ProjectNaming: Equatable {
    enum Place { case list, add, edit }

    var place: Place
    var id: ProjectID?
    var name = ""

    /// True when the vault shows what this asked for, so an unknown save worked.
    func isDone(in catalog: Catalog) -> Bool {
        if let id { catalog.project(id)?.name == name } else { catalog.projects.contains { $0.name == name } }
    }
}

/// A project save that waits for its reply.
struct SentProject: Equatable {
    let naming: ProjectNaming
    /// The `sheetGeneration` it was sent from. Another one means that the form is gone.
    let sheet: UInt64
}

/// A project that was not saved, or may not be.
struct ProjectProblem: Equatable {
    enum Reason: Equatable { case failure(VaultFailure), unconfirmed, sameName, longName }

    var naming: ProjectNaming
    let reason: Reason

    var title: String {
        switch reason {
        case .unconfirmed: "Hush could not confirm the project"
        case .failure, .sameName: "\(naming.name) was not saved"
        case .longName: "This name is too long"
        }
    }

    var message: String {
        switch reason {
        case .failure(.readOnly):
            "Your access token cannot change projects here. In Bitwarden, give its machine account write access, then try again."
        case .failure(let failure): failure.message(in: .vault)
        case .unconfirmed: "\(naming.name) may or may not be saved. Refresh to see if it is there."
        case .sameName: "There is already a project with this name. Use another name."
        case .longName: "A project name can have \(SecretLimits.key.characters) characters, or fewer with accents or emoji."
        }
    }
}

extension AppModel {
    /// The open form waits for a project it asked for. Saving now would leave that project out.
    var isFormWaitingForProject: Bool {
        guard let sentProject else { return false }
        return sentProject.naming.place != .list && sentProject.sheet == sheetGeneration
    }

    /// A project is on its way, or Hush looks for one.
    var isProjectBusy: Bool { sentProject != nil || checkedProject != nil }

    /// Asks for a name. One project is saved at a time, so a second Save cannot make the same one twice.
    func nameProject(_ naming: ProjectNaming) {
        guard !isProjectBusy, naming.place != .list || isSheetGone else { return }
        // One project is unknown at a time. Its question comes first, here if it still waits behind a form.
        if projectProblem?.reason == .unconfirmed {
            projectProblem?.naming.place = naming.place
            return
        }
        // An Edit that still waits for its secret gives way to what the person opened since.
        editRequest = nil
        projectNaming = naming
        isNamingProject = true
    }

    /// Sends the name once. A new project becomes the chosen one where the person asked for it.
    func saveProject() async {
        guard sentProject == nil, var naming = projectNaming, let catalog = store.phase.catalog else { return }
        projectNaming = nil
        // The form can close between the tap on Save and here. Its answer belongs to the list then.
        if sheet == nil { naming.place = .list }
        naming.name = naming.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !naming.name.isEmpty, naming.id.flatMap({ catalog.project($0)?.name }) != naming.name else { return }
        guard SecretLimits.key.fits(naming.name) else {
            projectProblem = ProjectProblem(naming: naming, reason: .longName)
            return
        }
        let isTaken = catalog.projects.contains {
            $0.id != naming.id && $0.name.localizedCaseInsensitiveCompare(naming.name) == .orderedSame
        }
        guard !isTaken else {
            projectProblem = ProjectProblem(naming: naming, reason: .sameName)
            return
        }
        let started = epoch
        let sent = SentProject(naming: naming, sheet: sheetGeneration)
        sentProject = sent
        let outcome = await store.saveProject(ProjectEdit(id: naming.id, name: naming.name))
        guard started == epoch else {
            // Hush locked while this waited for its turn. Nothing left, so nothing is unknown.
            if case .rejected = outcome, unfinished?.project?.name == naming.name, unfinished?.project?.id == naming.id { unfinished?.project = nil }
            return
        }
        sentProject = nil
        let isFormOpen = naming.place != .list && sent.sheet == sheetGeneration
        switch outcome {
        case .saved(let project):
            guard naming.id == nil else { return }
            switch naming.place {
            case .list: projectFilter = project.id
            case .add: if isFormOpen { changeDraft(\.projectID, to: project.id) }
            case .edit: if isFormOpen { changeEdit(\.projectID, to: project.id) }
            }
        case .rejected(let failure):
            showProjectProblem(.failure(failure), of: sent)
        case .unconfirmed:
            showProjectProblem(.unconfirmed, of: sent)
        }
    }

    /// On the form that asked, or on the list once that form is gone.
    private func showProjectProblem(_ reason: ProjectProblem.Reason, of sent: SentProject) {
        var naming = sent.naming
        if sent.sheet != sheetGeneration { naming.place = .list }
        projectProblem = ProjectProblem(naming: naming, reason: reason)
    }

    /// Looks whether an unknown save arrived. It only reads. Without an answer the question stays.
    func checkProject(_ naming: ProjectNaming) async {
        let (started, form) = (epoch, sheetGeneration)
        checkedProject = naming
        defer { if started == epoch { checkedProject = nil } }
        // A refresh that already runs can have asked before the save. This one asks after it.
        while isRefreshing, started == epoch, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        guard started == epoch else { return }
        let isAnswered = await refresh()
        guard started == epoch, !isAnswered else { return }
        showProjectProblem(.unconfirmed, of: SentProject(naming: naming, sheet: form))
    }
}

/// Shows the name question and its answer over the screen that asked. One screen owns each place, so a
/// form and the list behind it never both show it.
struct ProjectNamingAlerts: ViewModifier {
    @Bindable var model: AppModel
    let place: ProjectNaming.Place

    private var isNaming: Binding<Bool> {
        Binding(
            get: { model.isNamingProject && model.projectNaming?.place == place },
            // The typed name stays for Save, which can run after the alert is gone.
            set: { if !$0, model.projectNaming?.place == place { model.isNamingProject = false } }
        )
    }

    private var hasProblem: Binding<Bool> {
        Binding(
            get: {
                guard model.projectProblem?.naming.place == place else { return false }
                return place == .list ? model.listAlert == .project : !model.isAskingToDiscard && !model.isNamingProject
            },
            // A form that closes reports this late. By then the problem can belong to the list.
            set: { if !$0, model.projectProblem?.naming.place == place { model.projectProblem = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .alert(model.projectNaming?.id == nil ? "New project" : "Rename project", isPresented: isNaming) {
                TextField("Name", text: Binding(
                    get: { model.projectNaming?.name ?? "" },
                    set: { model.projectNaming?.name = $0 }
                ))
                .accessibilityIdentifier("project-name")
                Button("Save") { Task { await model.saveProject() } }
                Button("Cancel", role: .cancel) {}
            }
            .alert(model.projectProblem?.title ?? "", isPresented: hasProblem, presenting: model.projectProblem) { problem in
                if problem.reason == .unconfirmed {
                    Button("Refresh") { Task { await model.checkProject(problem.naming) } }
                } else {
                    Button("Try again") { model.nameProject(problem.naming) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
    }
}

/// Picks the project of a secret, or makes a new one.
struct ProjectPicker: View {
    let model: AppModel
    let catalog: Catalog
    let place: ProjectNaming.Place
    let identifier: String
    /// What no project is called. Nil when a project must be picked, except before the first pick.
    let noneLabel: String?
    @Binding var selection: ProjectID?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Side by side, both texts would break inside a word at the largest sizes.
    private var layout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
    }

    private var name: String {
        if model.isFormWaitingForProject { return "Saving" }
        return selection.flatMap { catalog.project($0)?.name } ?? noneLabel ?? "Choose"
    }

    var body: some View {
        Menu {
            Picker("Project", selection: $selection) {
                if let noneLabel { Text(noneLabel).tag(ProjectID?.none) }
                ForEach(catalog.projects) { project in
                    Text(project.name).tag(Optional(project.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Button { model.nameProject(ProjectNaming(place: place)) } label: {
                Label("New project", systemImage: "folder.badge.plus")
            }
            .disabled(model.isProjectBusy)
        } label: {
            layout {
                Text("Project").foregroundStyle(Color.primary)
                if !typeSize.isAccessibilitySize { Spacer() }
                HStack(spacing: 6) {
                    Text(name).multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .disabled(model.isFormWaitingForProject)
        .accessibilityLabel("Project, \(name)")
        .accessibilityIdentifier(identifier)
    }
}
