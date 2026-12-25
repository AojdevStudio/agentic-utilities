import Foundation
import os
import Testing
import UIKit
@testable import Hush

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ProjectTests {
    private let sent = OSAllocatedUnfairLock(initialState: [ProjectEdit]())

    /// `hold` runs before a project is answered. `projects` is what the vault lists.
    private func openModel(
        failure: String? = nil, hold: @escaping @Sendable () async -> Void = {},
        projects: @escaping @Sendable () -> [Project] = { [Fixture.infra, Fixture.cafe] }
    ) async -> AppModel {
        let sent = sent
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .read: return Reply.detail(Fixture.stripeDetail)
            case .project(let edit):
                sent.withLock { $0.append(edit) }
                await hold()
                if let failure { return Reply.error(failure) }
                return Reply.ok(["id": (edit.id?.rawValue ?? UUID()).uuidString, "name": edit.name])
            default: return Reply.catalog(Catalog(projects: projects(), secrets: [Fixture.stripe]))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store, clipboard: Clipboard(pasteboard: .withUniqueName()))
        model.enterForeground()
        await model.restore()
        // The tests below set a failed copy by hand. It counts for the clipboard as it is now.
        model.copyStartedAt = model.clipboard.changeCount
        return model
    }

    private func save(_ name: String, id: ProjectID? = nil, place: ProjectNaming.Place = .list, in model: AppModel) async {
        model.nameProject(ProjectNaming(place: place, id: id, name: name))
        // The alert closes before its Save button acts.
        model.isNamingProject = false
        await model.saveProject()
    }

    @Test func aNewProjectIsChosenWhereItWasAskedFor() async throws {
        let model = await openModel()
        await save(" Website ", in: model)
        let website = try #require(model.store.phase.catalog?.projects.first { $0.name == "Website" })
        #expect(model.projectFilter == website.id)

        model.openCreate()
        await save("Shop", place: .add, in: model)
        #expect(model.store.phase.catalog?.project(try #require(model.draft.projectID))?.name == "Shop")
        #expect(model.projectFilter == website.id, "the form changed the list behind it")
        model.cancelCreate()

        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.beginEdit(Fixture.stripe.id)
        await save("Server", place: .edit, in: model)
        #expect(model.store.phase.catalog?.project(try #require(model.edit?.projectID))?.name == "Server")
        #expect(model.edit?.canSave == true)
    }

    @Test func aRenameKeepsTheSecretsAndTheFilter() async {
        let model = await openModel()
        model.projectFilter = Fixture.cafe.id
        await save("Bakery", id: Fixture.cafe.id, in: model)
        #expect(model.store.phase.catalog?.project(Fixture.cafe.id)?.name == "Bakery")
        #expect(model.store.phase.catalog?.projects.count == 2)
        #expect(model.projectFilter == Fixture.cafe.id)
    }

    /// Two projects with one name look the same everywhere, so Hush does not make the second.
    @Test func aNameThatIsTakenIsNotSent() async {
        let model = await openModel()
        await save(Fixture.cafe.name.uppercased(), in: model)
        #expect(model.projectProblem?.reason == .sameName)
        #expect(sent.withLock { $0.isEmpty })
    }

    @Test func aNameThatIsTooLongIsNotSent() async {
        let model = await openModel()
        await save(String(repeating: "x", count: SecretLimits.key.characters + 1), in: model)
        #expect(model.projectProblem?.reason == .longName)
        #expect(sent.withLock { $0.isEmpty })
    }

    @Test func nothingIsSentForABlankOrUnchangedName() async {
        let model = await openModel()
        await save("  ", in: model)
        await save(Fixture.cafe.name, id: Fixture.cafe.id, in: model)
        #expect(model.projectProblem == nil)
        #expect(sent.withLock { $0.isEmpty })
    }

    @Test(arguments: [("read_only", ProjectProblem.Reason.failure(.readOnly)), ("network", .failure(.network)), ("unknown_write", .unconfirmed)])
    func aProjectThatWasNotSavedKeepsTheTypedName(code: String, reason: ProjectProblem.Reason) async {
        let model = await openModel(failure: code)
        await save("Website", in: model)
        #expect(model.projectProblem?.reason == reason)
        #expect(model.projectProblem?.naming.name == "Website")
        #expect(model.projectFilter == nil)
        #expect(sent.withLock { $0.count } == 1, "sent again by itself")
        model.lock()
        #expect(model.projectProblem == nil)
    }

    /// The answer belongs to the form that asked. A form that opened later keeps its own project.
    @Test func aLateProjectDoesNotChangeAnotherForm() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(hold: { await left.open(); await gate.wait() })
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.beginEdit(Fixture.stripe.id)
        async let save: Void = save("Shop", place: .edit, in: model)
        await left.wait()
        #expect(model.isFormWaitingForProject)
        model.cancelEdit()
        model.beginEdit(Fixture.stripe.id)
        let before = model.edit?.projectID
        #expect(!model.isFormWaitingForProject)
        await gate.open()
        await save
        #expect(model.edit?.projectID == before)
        #expect(model.edit?.canSave == false)
        #expect(model.store.phase.catalog?.projects.contains { $0.name == "Shop" } == true)
    }

    /// Tapping Save again, or saving the secret, must not make two projects or leave the project out.
    @Test func nothingElseIsSentWhileAProjectIsOnItsWay() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(hold: { await left.open(); await gate.wait() })
        model.openCreate()
        model.draft.key = "KEY"
        model.draft.value = "value"
        model.draft.projectID = Fixture.cafe.id
        async let first: Void = save("Shop", place: .add, in: model)
        await left.wait()
        await save("Shop", place: .add, in: model)
        await model.saveDraft()
        #expect(model.sheet == .create)
        #expect(!model.isSaving)
        await gate.open()
        await first
        #expect(sent.withLock { $0.count } == 1)
        #expect(model.draft.projectID != Fixture.cafe.id)
        #expect(model.sentProject == nil)
    }

    @Test func aProblemOfAClosedFormShowsOnTheList() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(failure: "network", hold: { await left.open(); await gate.wait() })
        model.openCreate()
        async let save: Void = save("Shop", place: .add, in: model)
        await left.wait()
        model.cancelCreate()
        await gate.open()
        await save
        #expect(model.projectProblem?.naming.place == .list)
        #expect(model.projectProblem?.reason == .failure(.network))
    }

    /// The first request still runs after a lock. Neither Refresh nor a new try may send the project again.
    @Test func aProjectThatStillRunsAfterALockIsNotSentAgain() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(hold: { await left.open(); await gate.wait() }, projects: { [Fixture.infra, Fixture.cafe] })
        async let first: Void = save("Shop", in: model)
        await left.wait()
        model.enterBackground()
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.projectProblem?.reason == .unconfirmed)
        model.projectProblem = nil
        await model.checkProject(ProjectNaming(place: .list, name: "Shop"))
        #expect(model.projectProblem?.reason == .unconfirmed, "the reply is not in yet")
        model.projectProblem = nil
        await save("shop", in: model)
        #expect(sent.withLock { $0.count } == 1)
        #expect(model.projectProblem?.reason == .unconfirmed)

        await gate.open()
        await first
        model.projectProblem = nil
        await model.checkProject(ProjectNaming(place: .list, name: "Shop"))
        #expect(model.projectProblem?.reason == .notFound)
        model.projectProblem = nil
        await save("Shop", in: model)
        #expect(sent.withLock { $0.count } == 2)
    }

    /// The form closes between the tap on Refresh and the look. The answer goes to the list, where someone sees it.
    @Test func aCheckOfAClosedFormAnswersOnTheList() async {
        let model = await openModel(failure: "unknown_write")
        await open(.add, in: model)
        await save("Shop", place: .add, in: model)
        #expect(model.projectProblem?.naming.place == .add)
        let sheet = model.sheetGeneration
        model.projectProblem = nil
        model.sheet = nil
        await model.checkProject(ProjectNaming(place: .add, name: "Shop"), sheet: sheet)
        #expect(model.projectProblem?.naming == ProjectNaming(place: .list, name: "Shop"))
        #expect(model.projectProblem?.reason == .notFound)
    }

    /// Two renames of one project would race on the server, whatever the names are.
    @Test func aRenameThatStillRunsHoldsTheNextOneBack() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(hold: { await left.open(); await gate.wait() })
        async let first: Void = save("Bakery", id: Fixture.cafe.id, in: model)
        await left.wait()
        model.enterBackground()
        model.enterForeground()
        await model.unlockByItself()
        model.projectProblem = nil
        await save("Coffee", id: Fixture.cafe.id, in: model)
        #expect(sent.withLock { $0.count } == 1)
        #expect(model.projectProblem?.naming.name == "Bakery", "the question is about the one that runs")
        await gate.open()
        await first
    }

    /// The project was sent from the list before a lock and still runs. A form that asks for it too must not keep
    /// the project it had, or Save would put the secret there.
    @Test(arguments: [ProjectNaming.Place.add, .edit])
    func aFormThatAsksForARunningProjectHasNoneChosen(place: ProjectNaming.Place) async {
        let model = await openModel()
        model.projectsOnTheWay = [RunningProject(vault: model.store.vaultIdentity, naming: ProjectNaming(place: .list, name: "Shop"))]
        await open(place, in: model)
        #expect(chosen(place, in: model) != nil)
        await save("Shop", place: place, in: model)
        #expect(sent.withLock { $0.isEmpty })
        #expect(model.projectProblem?.naming == ProjectNaming(place: place, name: "Shop"))
        #expect(chosen(place, in: model) == nil)
    }

    /// A project that still runs in the vault of the old token has nothing to do with the new one.
    @Test func aRunningProjectDoesNotHoldBackAnotherVault() async {
        let model = await openModel()
        let other = VaultIdentity(region: .eu, organizationID: UUID())
        model.projectsOnTheWay = [RunningProject(vault: other, naming: ProjectNaming(place: .list, name: "Shop"))]
        await save("Shop", in: model)
        #expect(sent.withLock { $0.count } == 1)
        #expect(model.projectProblem == nil)
    }

    /// Cmd-S works beside an alert. The secret must not go to the project from before while Hush says that
    /// the new one was not saved.
    @Test(arguments: [ProjectNaming.Place.add, .edit])
    func saveWaitsForTheMessageAboutAProject(place: ProjectNaming.Place) async {
        let model = await openModel(failure: "read_only")
        await open(place, in: model)
        if place == .add {
            model.changeDraft(\.key, to: "KEY")
            model.changeDraft(\.value, to: "value")
        } else {
            model.changeEdit(\.note, to: "mine")
        }
        await save("Shop", place: place, in: model)
        #expect(model.projectProblem?.naming.place == place)
        if place == .add { await model.saveDraft() } else { await model.saveEdit() }
        #expect(model.sheet == (place == .add ? .create : .edit))
        #expect(!model.isSaving && model.store.pendingCreate == nil)
        #expect(model.edit?.notice == nil)
        model.projectProblem = nil
        #expect(!model.isAsking(in: place))
    }

    /// Hush locked before the answer. After the unlock it says so, unless the list shows the project.
    @Test(arguments: [true, false])
    func aProjectOnItsWayIsNamedAfterTheUnlock(arrived: Bool) async {
        let (left, gate) = (Gate(), Gate())
        let listed = OSAllocatedUnfairLock(initialState: [Fixture.infra, Fixture.cafe])
        let model = await openModel(hold: { await left.open(); await gate.wait() }, projects: { listed.withLock { $0 } })
        async let save: Void = save("Shop", in: model)
        await left.wait()
        model.enterBackground()
        #expect(model.projectProblem == nil)
        await gate.open()
        await save
        #expect(model.projectProblem == nil, "a late answer reached the lock screen")
        if arrived { listed.withLock { $0.append(Project(id: ProjectID(UUID()), name: "Shop")) } }
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.projectProblem?.reason == (arrived ? nil : .unconfirmed))
        #expect(sent.withLock { $0.count } == 1)
    }

    /// Opens a form with a project chosen.
    private func open(_ place: ProjectNaming.Place, in model: AppModel) async {
        if place == .add {
            model.openCreate()
            model.changeDraft(\.projectID, to: Fixture.cafe.id)
        } else {
            model.selection = Fixture.stripe.id
            await model.loadDetail(Fixture.stripe.id)
            model.beginEdit(Fixture.stripe.id)
        }
    }

    private func chosen(_ place: ProjectNaming.Place, in model: AppModel) -> ProjectID? {
        place == .add ? model.draft.projectID : model.edit?.projectID
    }

    /// The reply was lost. The project from before must not stay chosen, or Save puts the secret there.
    @Test(arguments: [ProjectNaming.Place.add, .edit])
    func aLostReplyLeavesNoProjectChosen(place: ProjectNaming.Place) async throws {
        let listed = OSAllocatedUnfairLock(initialState: [Fixture.infra, Fixture.cafe])
        let model = await openModel(failure: "unknown_write", projects: { listed.withLock { $0 } })
        await open(place, in: model)
        #expect(chosen(place, in: model) != nil)
        await save("Shop", place: place, in: model)
        #expect(model.projectProblem?.reason == .unconfirmed)
        #expect(chosen(place, in: model) == nil)

        let naming = try #require(model.projectProblem?.naming)
        model.projectProblem = nil
        await model.checkProject(naming)
        #expect(model.projectProblem?.reason == .notFound)
        model.projectProblem = nil
        listed.withLock { $0.append(Project(id: ProjectID(UUID()), name: "Shop")) }
        await model.checkProject(naming)
        #expect(model.projectProblem == nil)
        #expect(chosen(place, in: model) == nil, "Hush does not guess, the person chooses")

        if place == .add {
            model.changeDraft(\.key, to: "KEY")
            model.changeDraft(\.value, to: "value")
            await model.saveDraft()
            #expect(model.draft.invalid == .missingProject)
        } else {
            await model.saveEdit()
            #expect(model.edit?.invalid == .missingProject)
        }
    }

    /// Bitwarden answers 400 when the plan allows no more projects. "Check the values" would send people the wrong way.
    @Test func aFullPlanIsNamed() async {
        let model = await openModel(failure: "invalid_request")
        await save("Shop", in: model)
        #expect(model.projectProblem?.message.contains("free plan allows 3") == true)
        await save("Bakery", id: Fixture.cafe.id, in: model)
        #expect(model.projectProblem?.message.contains("free plan") == false)
    }

    /// Nothing was made, so the choice from before is still the right one.
    @Test(arguments: [ProjectNaming.Place.add, .edit])
    func aRefusedProjectKeepsTheChoice(place: ProjectNaming.Place) async {
        let model = await openModel(failure: "read_only")
        await open(place, in: model)
        let before = chosen(place, in: model)
        await save("Shop", place: place, in: model)
        #expect(model.projectProblem?.reason == .failure(.readOnly))
        #expect(chosen(place, in: model) == before)
    }

    /// Hush locks while the project is on its way. The form comes back without the project from before.
    @Test(arguments: [ProjectNaming.Place.add, .edit], [true, false])
    func aFormComesBackWithoutTheProjectFromBefore(place: ProjectNaming.Place, arrived: Bool) async {
        let (left, gate) = (Gate(), Gate())
        let listed = OSAllocatedUnfairLock(initialState: [Fixture.infra, Fixture.cafe])
        let model = await openModel(hold: { await left.open(); await gate.wait() }, projects: { listed.withLock { $0 } })
        await open(place, in: model)
        async let save: Void = save("Shop", place: place, in: model)
        await left.wait()
        model.enterBackground()
        await gate.open()
        await save
        if arrived { listed.withLock { $0.append(Project(id: ProjectID(UUID()), name: "Shop")) } }
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.sheet == (place == .add ? .create : .edit))
        #expect(chosen(place, in: model) == nil)
        #expect(model.projectProblem?.reason == (arrived ? nil : .unconfirmed))
    }

    /// One project is unknown at a time. A form that wants another one hears about the first.
    @Test func aQuestionThatWaitsBehindAFormComesFirst() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(failure: "unknown_write", hold: { await left.open(); await gate.wait() })
        async let save: Void = save("Shop", in: model)
        await left.wait()
        await open(.add, in: model)
        await gate.open()
        await save
        #expect(model.projectProblem?.naming.place == .list)
        model.nameProject(ProjectNaming(place: .add))
        #expect(!model.isNamingProject)
        #expect(model.projectProblem?.naming == ProjectNaming(place: .add, name: "Shop"))
        #expect(model.draft.projectID == Fixture.cafe.id, "the form did not ask for that one")
        #expect(sent.withLock { $0.count } == 1)
    }

    /// While Hush looks for a project nobody can start another one, so there is never a second question.
    @Test func noProjectStartsWhileHushLooksForOne() async throws {
        let model = await openModel(failure: "unknown_write")
        await save("Shop", in: model)
        let naming = try #require(model.projectProblem?.naming)
        model.projectProblem = nil
        model.checkedProject = SentProject(naming: naming, sheet: model.sheetGeneration)
        model.nameProject(ProjectNaming(place: .list))
        #expect(!model.isNamingProject)
        await model.checkProject(naming)
        #expect(!model.isProjectBusy)
    }

    /// A rename, or a project of the list, is not about the form that is open or came back.
    @Test func aRenameLeavesTheProjectOfAFormAlone() async throws {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(hold: { await left.open(); await gate.wait() })
        async let save: Void = save("Bakery", id: Fixture.cafe.id, in: model)
        await left.wait()
        await open(.add, in: model)
        model.enterBackground()
        await gate.open()
        await save
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.sheet == .create)
        #expect(model.projectProblem?.naming.place == .list)
        #expect(model.listAlert == nil, "it waits until the form is gone")
        #expect(model.draft.projectID == Fixture.cafe.id)
        model.projectProblem = nil
        await self.save("Bakery", id: Fixture.cafe.id, place: .add, in: model)
        #expect(model.draft.projectID == Fixture.cafe.id)
    }

    /// Hush locks while it looks for the project of a form that is gone. Another form of the same kind is open.
    @Test func aCheckForAClosedFormStaysOutOfTheNextOne() async throws {
        let (asked, gate) = (Gate(), Gate())
        let isHeld = OSAllocatedUnfairLock(initialState: false)
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .project: return Reply.error("unknown_write")
            default:
                if isHeld.withLock({ $0 }) { await asked.open(); await gate.wait() }
                return Reply.catalog(Catalog(projects: [Fixture.cafe], secrets: []))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        model.openCreate()
        await save("Shop", place: .add, in: model)
        let naming = try #require(model.projectProblem?.naming)
        model.projectProblem = nil
        isHeld.withLock { $0 = true }
        async let check: Void = model.checkProject(naming)
        await asked.wait()
        model.cancelCreate()
        model.openCreate()
        model.changeDraft(\.projectID, to: Fixture.cafe.id)
        model.changeDraft(\.key, to: "KEY")
        model.enterBackground()
        isHeld.withLock { $0 = false }
        await gate.open()
        await check
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.sheet == .create)
        #expect(model.projectProblem?.naming.place == .list, "it is not about the form that came back")
        #expect(model.draft.projectID == Fixture.cafe.id)
    }

    /// Cmd-N and Cmd-comma beside a message would set a sheet that iOS never shows.
    @Test func aShortcutBesideAMessageOpensNothing() async {
        let model = await openModel()
        model.projectProblem = ProjectProblem(naming: ProjectNaming(place: .list, name: "Shop"), reason: .unconfirmed)
        #expect(model.listAlert == .project)
        model.openCreate()
        model.openSettings()
        #expect(model.sheet == nil)
        model.projectProblem = nil
        model.openSettings()
        #expect(model.sheet == .settings)
    }

    /// Cmd-S works beside an alert. The secret must not leave before the project is clear.
    @Test func aFormDoesNotSaveWhileItAsksForAName() async {
        let model = await openModel()
        await open(.add, in: model)
        model.changeDraft(\.key, to: "KEY")
        model.changeDraft(\.value, to: "value")
        model.nameProject(ProjectNaming(place: .add))
        await model.saveDraft()
        #expect(model.sheet == .create)
        #expect(!model.isSaving)
        #expect(model.store.pendingCreate == nil)
    }

    /// The form that would show the problem can close by itself. The list shows it then.
    @Test func aProblemMovesToTheListWhenItsFormCloses() async {
        let model = await openModel(failure: "unknown_write")
        model.openCreate()
        await save("Shop", place: .add, in: model)
        #expect(model.projectProblem?.naming.place == .add)
        model.sheet = nil
        #expect(model.projectProblem?.naming.place == .list)
    }

    /// The form closed after the tap on Save and before the request began.
    @Test func aFormThatClosedBeforeTheRequestLeavesItsProblemToTheList() async {
        let model = await openModel()
        model.openCreate()
        model.nameProject(ProjectNaming(place: .add))
        model.projectNaming?.name = Fixture.infra.name
        model.sheet = nil
        await model.saveProject()
        #expect(model.projectProblem?.reason == .sameName)
        #expect(model.projectProblem?.naming.place == .list)
        model.projectProblem = nil
        // Another form does not take over the question of the one before it.
        model.openCreate()
        model.nameProject(ProjectNaming(place: .add, name: Fixture.infra.name))
        model.sheet = nil
        model.openCreate()
        await model.saveProject()
        #expect(model.projectProblem?.naming.place == .list)
    }

    /// An edit that comes back after a lock can end before its sheet was ever on screen.
    @Test func aSheetThatNeverCameUpHoldsNoAlertBack() async {
        let model = await openModel()
        model.openCreate()
        model.deleteProblem = DeleteProblem(secret: Fixture.stripe, failure: nil)
        #expect(model.visibleDeleteProblem == nil)
        model.sheet = nil
        #expect(model.visibleDeleteProblem != nil)
    }

    /// iOS drops the second of two alerts. The one on screen stays, also when a more pressing one arrives.
    @Test func answersOnTheListComeOneAfterTheOther() async {
        let model = await openModel()
        model.projectProblem = ProjectProblem(naming: ProjectNaming(place: .list, name: "Shop"), reason: .unconfirmed)
        #expect(model.listAlert == .project)
        model.copyProblem = CopyProblem(secret: Fixture.stripe, failure: .network)
        model.deleteProblem = DeleteProblem(secret: Fixture.stripe, failure: nil)
        #expect(model.listAlert == .project, "an alert on screen was replaced")
        #expect(model.visibleDeleteProblem == nil)
        model.projectProblem = nil
        #expect(model.visibleDeleteProblem != nil)
        #expect(model.visibleCopyProblem == nil)
        model.visibleDeleteProblem = nil
        #expect(model.visibleCopyProblem != nil)
        model.visibleCopyProblem = nil
        #expect(model.listAlert == nil)
    }

    @Test func anAnswerWaitsForAQuestionAndForASheet() async {
        let model = await openModel()
        model.askToDelete(Fixture.stripe.id)
        model.copyProblem = CopyProblem(secret: Fixture.stripe, failure: .network)
        #expect(model.listAlert == nil, "the delete question is on screen")
        model.deleteTarget = nil
        #expect(model.listAlert == .copy)
        // A form that comes back after an unlock opens in the same moment, before the alert was on screen.
        model.sheet = .create
        #expect(model.listAlert == nil)
        model.sheet = nil
        #expect(model.listAlert == .copy)
    }

    /// "Try again" closes one alert and opens the question in the same moment. Nothing may come between them.
    @Test func aQuestionGoesBeforeAnAnswerThatWaits() async {
        let model = await openModel()
        model.projectProblem = ProjectProblem(naming: ProjectNaming(place: .list, name: "Shop"), reason: .sameName)
        model.deleteProblem = DeleteProblem(secret: Fixture.stripe, failure: nil)
        model.projectProblem = nil
        model.nameProject(ProjectNaming(place: .list, name: "Shop"))
        #expect(model.isNamingProject)
        #expect(model.listAlert == nil, "two alerts at once, iOS drops one")
        model.isNamingProject = false
        #expect(model.listAlert == .delete)
    }

    /// The form waits until the alert is gone. iOS drops a sheet that comes up beside an alert.
    @Test func aFormThatWaitsForItsSecretWaitsForAnAlertToo() async {
        let model = await openModel()
        model.selection = Fixture.stripe.id
        model.editRequest = Fixture.stripe.id
        model.copyProblem = CopyProblem(secret: Fixture.stripe, failure: .network)
        await model.loadDetail(Fixture.stripe.id)
        #expect(model.sheet == nil)
        #expect(model.listAlert == .copy)
        model.visibleCopyProblem = nil
        #expect(model.sheet == nil, "a tap can still ask a question in this moment")
        await settle()
        #expect(model.sheet == .edit)
        #expect(model.listAlert == nil)
        model.cancelEdit()

        // What the person opens later replaces it.
        model.editRequest = Fixture.stripe.id
        model.nameProject(ProjectNaming(place: .list))
        model.isNamingProject = false
        await settle()
        #expect(model.sheet == nil)
    }

    private func settle() async {
        for _ in 0 ..< 20 { await Task.yield() }
    }

    /// "Try again" with an edit form that waits: the question comes, the form does not.
    @Test func tryAgainGoesBeforeAFormThatWaits() async {
        let model = await openModel()
        model.projectProblem = ProjectProblem(naming: ProjectNaming(place: .list, name: "Shop"), reason: .sameName)
        model.selection = Fixture.stripe.id
        model.editRequest = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.projectProblem = nil
        model.nameProject(ProjectNaming(place: .list, name: "Shop"))
        await settle()
        #expect(model.isNamingProject)
        #expect(model.sheet == nil)
    }

    /// The form was saved by keyboard while its question for a name was open. The question goes with it.
    @Test func aQuestionOfAFormGoesWithTheForm() async {
        let model = await openModel()
        model.openCreate()
        model.nameProject(ProjectNaming(place: .add))
        #expect(!model.isAskingOnList)
        model.sheet = nil
        #expect(!model.isNamingProject)
        model.copyProblem = CopyProblem(secret: Fixture.stripe, failure: .network)
        #expect(model.listAlert == .copy)
    }

    /// A sheet that is still on its way out holds a form back like an open one.
    @Test func aFormWaitsUntilTheSheetBeforeItIsGone() async {
        let model = await openModel()
        model.selection = Fixture.stripe.id
        await model.loadDetail(Fixture.stripe.id)
        model.sheet = .settings
        model.isSheetOnScreen = true
        model.sheet = nil
        model.beginEdit(Fixture.stripe.id)
        #expect(model.sheet == nil)
        model.sheetClosed()
        await settle()
        #expect(model.sheet == .edit)
    }

    /// Hush locked while it looked for the project. The name is not lost.
    @Test func aCheckThatALockCutsShortKeepsTheName() async {
        let (asked, gate) = (Gate(), Gate())
        let lists = OSAllocatedUnfairLock(initialState: 0)
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .project: return Reply.error("unknown_write")
            default:
                if lists.withLock({ $0 += 1; return $0 }) == 2 { await asked.open(); await gate.wait() }
                return Reply.catalog(Catalog(projects: [Fixture.cafe], secrets: [Fixture.stripe]))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        await save("Shop", in: model)
        model.projectProblem = nil
        let check = Task { await model.checkProject(ProjectNaming(place: .list, name: "Shop")) }
        await asked.wait()
        // Another project would wait behind the look, and the lock would remember only that one.
        let other = Task { await save("Billing", in: model) }
        for _ in 0 ..< 20 { await Task.yield() }
        model.enterBackground()
        await gate.open()
        await check.value
        await other.value
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.projectProblem?.naming.name == "Shop")
        #expect(model.projectProblem?.reason == .unconfirmed)
    }

    /// The refresh that runs already fails, and so does the one of the check. The question must come back.
    @Test func aCheckWithoutAnAnswerKeepsTheQuestion() async {
        let (asked, gate) = (Gate(), Gate())
        let isHeld = OSAllocatedUnfairLock(initialState: false)
        let sent = sent
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .project(let edit): sent.withLock { $0.append(edit) }; return Reply.error("unknown_write")
            case .catalog where isHeld.withLock({ $0 }):
                await asked.open(); await gate.wait()
                return Reply.error("network")
            default: return Reply.catalog(Catalog(projects: [Fixture.cafe], secrets: []))
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        await save("Shop", in: model)
        let problem = model.projectProblem
        isHeld.withLock { $0 = true }
        async let refresh = model.refresh()
        await asked.wait()
        model.projectProblem = nil
        async let check: Void = model.checkProject(ProjectNaming(place: .list, name: "Shop"))
        await gate.open()
        #expect(await refresh == false)
        await check
        #expect(model.projectProblem == problem)
    }

    /// The Lock button erases typed text. A project that may still arrive is named after the unlock.
    @Test func theLockButtonKeepsTheNameOfAnUnknownProject() async {
        let (left, gate) = (Gate(), Gate())
        let model = await openModel(hold: { await left.open(); await gate.wait() })
        async let save: Void = save("Shop", in: model)
        await left.wait()
        model.lock()
        #expect(model.projectProblem == nil)
        await model.unlock()
        #expect(model.projectProblem?.naming.name == "Shop")
        #expect(model.projectProblem?.reason == .unconfirmed)
        await gate.open()
        await save
    }

    /// Hush locks while a write waits behind a slow refresh. It never left, so nothing may be called unknown.
    @Test(arguments: ["delete", "project", "project in add", "project in edit", "edit"])
    func aWriteThatNeverLeftIsNotCalledUnknown(kind: String) async {
        let (asked, gate) = (Gate(), Gate())
        let lists = OSAllocatedUnfairLock(initialState: 0)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let backend = FakeBackend { request in
            switch request {
            case .login: return Reply.login()
            case .read: return Reply.detail(Fixture.stripeDetail)
            case .catalog:
                if lists.withLock({ $0 += 1; return $0 }) == 2 { await asked.open(); await gate.wait() }
                return Reply.catalog(Catalog(projects: [Fixture.infra, Fixture.cafe], secrets: [Fixture.stripe]))
            default:
                writes.withLock { $0 += 1 }
                return Reply.error("unknown_write")
            }
        }
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(), makeConnection: backend.factory)
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        if kind == "edit" {
            model.selection = Fixture.stripe.id
            await model.loadDetail(Fixture.stripe.id)
            model.beginEdit(Fixture.stripe.id)
            model.changeEdit(\.note, to: "mine")
        }
        if kind == "project in add" { await open(.add, in: model) }
        if kind == "project in edit" { await open(.edit, in: model) }
        let refresh = Task { await model.refresh() }
        await asked.wait()
        let write = Task {
            switch kind {
            case "delete": await model.delete(Fixture.stripe)
            case "project": await save("Shop", in: model)
            case "project in add": await save("Shop", place: .add, in: model)
            case "project in edit": await save("Shop", place: .edit, in: model)
            default: await model.saveEdit()
            }
        }
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(model.sentDelete != nil || model.sentProject != nil || model.isSaving, "it does not wait yet")
        model.enterBackground()
        await gate.open()
        _ = await refresh.value
        await write.value
        model.enterForeground()
        await model.unlockByItself()
        #expect(writes.withLock { $0 } == 0)
        #expect(model.deleteProblem == nil)
        #expect(model.projectProblem == nil)
        if kind == "edit" {
            #expect(model.sheet == .edit)
            #expect(model.edit?.note == "mine")
            #expect(model.edit?.notice == nil)
            #expect(model.edit?.canSave == true)
        }
        // The form asked for a project that never left, so it has the one from before.
        if kind == "project in add" {
            #expect(model.sheet == .create)
            #expect(model.draft.projectID == Fixture.cafe.id)
        }
        if kind == "project in edit" {
            #expect(model.sheet == .edit)
            #expect(model.edit?.projectID == Fixture.stripeDetail.projectID)
            #expect(model.edit?.isChanged == false)
        }
    }
}
