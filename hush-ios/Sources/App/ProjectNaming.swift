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

/// A project save that still runs, also after a lock. Another vault can have a project of the same name.
struct RunningProject: Equatable {
    let vault: VaultIdentity?
    let naming: ProjectNaming
}

/// A project save that waits for its reply.
struct SentProject: Equatable {
    let naming: ProjectNaming
    /// The `sheetGeneration` it was sent from. Another one means that the form is gone.
    let sheet: UInt64
}

/// A project that was not saved, or may not be.
struct ProjectProblem: Equatable {
    enum Reason: Equatable { case failure(VaultFailure), unconfirmed, notFound, sameName, longName }

    var naming: ProjectNaming
    let reason: Reason

    var title: String {
        switch reason {
        case .unconfirmed: "Hush could not confirm the project"
        case .notFound where naming.id != nil: "The project still has its old name"
        case .notFound: "Bitwarden does not show \(naming.name)"
        case .failure, .sameName: "\(naming.name) was not saved"
        case .longName: "This name is too long"
        }
    }

    var message: String {
        switch reason {
        case .failure(.readOnly):
            "Your access token cannot change projects here. In Bitwarden, give its machine account write access, then try again."
        // The name was checked before, so what is left is the number of projects.
        case .failure(.invalidInput) where naming.id == nil:
            "Bitwarden refused another project. Its free plan allows 3, so they may be used up."
        case .failure(let failure): failure.message(in: .vault)
        case .unconfirmed where naming.place != .list && naming.id == nil:
            "\(naming.name) may or may not be saved. Refresh, then choose the project for this secret."
        case .unconfirmed: "\(naming.name) may or may not be saved. Refresh to see if it is there."
        case .notFound where naming.id != nil: "The new name was probably not saved. Try again."
        case .notFound:
            "\(naming.name) was probably not saved. If you try again and it still arrives, you have two projects with this name."
        case .sameName: "There is already a project with this name. Use another name."
        case .longName: "A project name can have \(SecretLimits.key.characters.formatted()) characters, fewer with accents, emoji or other alphabets."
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
        projectNamingSheet = sheetGeneration
        isNamingProject = true
    }

    /// Sends the name once. A new project becomes the chosen one where the person asked for it.
    func saveProject() async {
        guard sentProject == nil, var naming = projectNaming, let catalog = store.phase.catalog else { return }
        projectNaming = nil
        isNamingProject = false
        naming.name = naming.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !naming.name.isEmpty, naming.id.flatMap({ catalog.project($0)?.name }) != naming.name else { return }
        // The form can close between the tap on Save and here, so this counts from the question on.
        let sent = SentProject(naming: naming, sheet: projectNamingSheet)
        guard SecretLimits.key.fits(naming.name) else { return showProjectProblem(.longName, of: sent) }
        let isTaken = catalog.projects.contains {
            $0.id != naming.id && $0.name.localizedCaseInsensitiveCompare(naming.name) == .orderedSame
        }
        guard !isTaken else { return showProjectProblem(.sameName, of: sent) }
        // Sent before a lock and still running. A second one would make the same project twice.
        if var running = onTheWay(naming) {
            // As below: the person asked for a new project, so the secret must not go to the one from before.
            setProject(nil, in: sent)
            running.place = naming.place
            return showProjectProblem(.unconfirmed, of: SentProject(naming: running, sheet: projectNamingSheet))
        }
        let started = epoch
        // Nothing is chosen until the answer is clear. A lost one must not leave the secret in the project before.
        let (before, patch) = (projectOfForm(naming.place), edit?.patch)
        setProject(nil, in: sent)
        sentProject = sent
        let running = RunningProject(vault: store.vaultIdentity, naming: naming)
        projectsOnTheWay.append(running)
        let outcome = await store.saveProject(ProjectEdit(id: naming.id, name: naming.name))
        projectsOnTheWay.firstIndex(of: running).map { _ = projectsOnTheWay.remove(at: $0) }
        guard started == epoch else {
            // Hush locked while this waited for its turn. Nothing left, so nothing is unknown.
            guard case .rejected = outcome, let waiting = unfinished?.project,
                  waiting.name == naming.name, waiting.id == naming.id else { return }
            unfinished?.project = nil
            // The form that asked comes back with the project it had.
            if naming.id == nil, waiting.place == .add { unfinished?.draft?.projectID = before }
            if naming.id == nil, waiting.place == .edit, let patch { unfinished?.edit?.patch.projectID = patch.projectID }
            return
        }
        sentProject = nil
        switch outcome {
        case .saved(let project):
            if naming.place == .list, naming.id == nil { projectFilter = project.id }
            setProject(project.id, in: sent)
        case .rejected(let failure):
            setProject(before, in: sent)
            showProjectProblem(.failure(failure), of: sent)
        case .unconfirmed:
            showProjectProblem(.unconfirmed, of: sent)
        }
    }

    /// A request that still runs for the same new name, or for any name of the same project.
    private func onTheWay(_ naming: ProjectNaming) -> ProjectNaming? {
        projectsOnTheWay.first {
            $0.vault == store.vaultIdentity && $0.naming.id == naming.id
                && (naming.id != nil || $0.naming.name.localizedCaseInsensitiveCompare(naming.name) == .orderedSame)
        }?.naming
    }

    private func projectOfForm(_ place: ProjectNaming.Place) -> ProjectID? {
        switch place {
        case .list: nil
        case .add: draft.projectID
        case .edit: edit?.projectID
        }
    }

    /// A new project, and only in the form that asked, while it is open.
    private func setProject(_ project: ProjectID?, in sent: SentProject) {
        guard sent.naming.id == nil, sent.sheet == sheetGeneration else { return }
        switch sent.naming.place {
        case .list: break
        case .add: changeDraft(\.projectID, to: project)
        case .edit: changeEdit(\.projectID, to: project)
        }
    }

    /// On the form that asked, or on the list once that form is gone.
    func placed(_ sent: SentProject) -> ProjectNaming {
        var naming = sent.naming
        if sent.sheet != sheetGeneration { naming.place = .list }
        return naming
    }

    private func showProjectProblem(_ reason: ProjectProblem.Reason, of sent: SentProject) {
        projectProblem = ProjectProblem(naming: placed(sent), reason: reason)
    }

    /// Looks whether an unknown save arrived. It only reads. Without an answer the question stays.
    /// `sheet` is the `sheetGeneration` of the tap. The form can close before this starts.
    func checkProject(_ naming: ProjectNaming, sheet: UInt64? = nil) async {
        let started = epoch
        let sent = SentProject(naming: naming, sheet: sheet ?? sheetGeneration)
        checkedProject = sent
        defer { if started == epoch { checkedProject = nil } }
        // A refresh that already runs can have asked before the save. This one asks after it.
        while isRefreshing, started == epoch, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        guard started == epoch else { return }
        // A list that was asked for before the reply is in proves nothing about it.
        let isStillRunning = onTheWay(naming) != nil
        let isAnswered = await refresh()
        guard started == epoch else { return }
        guard isAnswered, let catalog = store.phase.catalog else { return showProjectProblem(.unconfirmed, of: sent) }
        if !naming.isDone(in: catalog) { showProjectProblem(isStillRunning ? .unconfirmed : .notFound, of: sent) }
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
                return place == .list ? model.listAlert == .project : !model.isAskingToDiscard && !model.isAskingToGenerate && !model.isNamingProject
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
                    Button("Refresh") { [sheet = model.sheetGeneration] in Task { await model.checkProject(problem.naming, sheet: sheet) } }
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
