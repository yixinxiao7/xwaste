import CoreData
import Testing
@testable import xwaste

/// Losing or leaving a household: the active one must always be a live one, and
/// nothing the user made may be cascaded away with a provisional one.
@MainActor
struct HouseholdLifecycleTests {
    let controller = PersistenceController(inMemory: true)
    var context: NSManagedObjectContext { controller.container.viewContext }

    /// Stands in for a household arriving by CloudKit import.
    private func insertHousehold() throws -> Household {
        let household = Household(context: context)
        household.id = UUID()
        household.createdAt = Date(timeIntervalSince1970: 0)
        try context.save()
        return household
    }

    private func delete(_ household: Household) throws {
        context.delete(household)
        try context.save()
    }

    private func households() throws -> [Household] {
        try context.fetch(Household.fetchRequest())
    }

    @Test("A recipe alone keeps the provisional household from being replaced")
    func recipeBlocksAdoption() throws {
        let invented = try #require(controller.activeHousehold)
        RecipeStore.create(name: "Onion Soup", summary: "", imageData: nil,
                           ingredients: [RecipeIngredientDraft(name: "Onion", quantity: 1)],
                           steps: [RecipeStepDraft(text: "Simmer.")],
                           household: invented, context: context)
        _ = try insertHousehold()

        #expect(!controller.adoptSyncedHouseholdIfPresent())
        #expect(controller.activeHousehold == invented)
        #expect(invented.recipesArray.count == 1)
    }

    @Test("Leaving with no personal household creates one that is not provisional")
    func leavingCreatesPersonalHousehold() throws {
        try delete(try #require(controller.activeHousehold))

        controller.activatePersonalHousehold()

        let remaining = try households()
        #expect(remaining.count == 1)
        #expect(controller.activeHousehold == remaining.first)
        #expect(!controller.activeHouseholdWasAutoCreated)
    }

    @Test("Losing the active household falls back to a remaining one")
    func restorePicksRemainingHousehold() throws {
        let invented = try #require(controller.activeHousehold)
        let other = try insertHousehold()
        try delete(invented)

        #expect(controller.restoreActiveHouseholdIfDeleted())
        #expect(controller.activeHousehold == other)
        #expect(!controller.activeHouseholdWasAutoCreated)
    }

    @Test("A removal the view context has not merged yet is still noticed")
    func restoreNoticesUnmergedRemoval() throws {
        let lost = try #require(controller.activeHousehold)
        let lostID = lost.objectID
        let background = controller.container.newBackgroundContext()
        try background.performAndWait {
            background.delete(try background.existingObject(with: lostID))
            try background.save()
        }

        #expect(controller.restoreActiveHouseholdIfDeleted())
        #expect(controller.activeHousehold.objectID != lostID)
    }

    @Test("Losing the only household creates a provisional one that can be adopted over")
    func restoreCreatesProvisionalHousehold() throws {
        let invented = try #require(controller.activeHousehold)
        controller.activate(invented)   // an explicit choice, so not provisional
        try delete(invented)

        #expect(controller.restoreActiveHouseholdIfDeleted())
        #expect(controller.activeHouseholdWasAutoCreated)
        #expect(try households() == [controller.activeHousehold])

        let reimported = try insertHousehold()
        #expect(controller.adoptSyncedHouseholdIfPresent())
        #expect(controller.activeHousehold == reimported)
    }

    @Test("Restoring is a no-op while the active household is alive")
    func restoreLeavesLiveHouseholdAlone() throws {
        let invented = try #require(controller.activeHousehold)
        _ = try insertHousehold()

        #expect(!controller.restoreActiveHouseholdIfDeleted())
        #expect(controller.activeHousehold == invented)
        #expect(controller.activeHouseholdWasAutoCreated)
    }
}

/// Joining, losing and leaving a *shared* household, which takes two real
/// stores: the in-memory stack has no shared one. Both are plain SQLite files
/// in a temporary directory, with no CloudKit, and inserting or deleting rows
/// stands in for imports and purges.
@MainActor
struct SharedHouseholdTests {
    private final class Sandbox {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let suiteName = "SharedHouseholdTests-\(UUID().uuidString)"
        lazy var defaults = UserDefaults(suiteName: suiteName)!

        func launch() throws -> PersistenceController {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return PersistenceController(storeDirectory: directory, defaults: defaults)
        }

        var joinPending: Bool { defaults.bool(forKey: "pendingShareJoin") }

        /// The stores are left attached: an observer task still queued would
        /// crash saving into a coordinator that has none.
        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private func insert(_ id: UUID = UUID(), shared: Bool,
                        into controller: PersistenceController) throws -> Household {
        let context = controller.container.viewContext
        let household = Household(context: context)
        household.id = id
        household.createdAt = Date(timeIntervalSince1970: 0)
        let store = shared ? controller.sharedPersistentStore : controller.privatePersistentStore
        context.assign(household, to: try #require(store))
        try context.save()
        return household
    }

    private func purge(_ households: Household..., from controller: PersistenceController) throws {
        households.forEach(controller.container.viewContext.delete)
        try controller.container.viewContext.save()
    }

    /// What an import does: announce a remote change, then let the observers'
    /// main-actor tasks, queued ahead of this one, run.
    private func deliverImport() async {
        NotificationCenter.default.post(name: .NSPersistentStoreRemoteChange, object: nil)
        await Task { @MainActor in }.value
    }

    /// A launched app that has joined a shared household.
    private func joined(_ sandbox: Sandbox, id: UUID = UUID())
        throws -> (PersistenceController, Household) {
        let controller = try sandbox.launch()
        let shared = try insert(id, shared: true, into: controller)
        controller.awaitSharedHousehold()
        #expect(controller.activeHousehold == shared)
        #expect(!sandbox.joinPending)
        return (controller, shared)
    }

    @Test("A purged shared household is active again once it returns")
    func purgedSharedHouseholdReturns() async throws {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        let id = UUID()
        let (controller, shared) = try joined(sandbox, id: id)
        // Removed behind the view context's back, so the object still looks alive.
        let sharedID = shared.objectID
        let background = controller.container.newBackgroundContext()
        try background.performAndWait {
            background.delete(try background.existingObject(with: sharedID))
            try background.save()
        }

        await deliverImport()
        #expect(controller.activeHousehold.objectID != sharedID)
        #expect(sandbox.joinPending)

        let returned = try insert(id, shared: true, into: controller)
        await deliverImport()
        #expect(controller.activeHousehold == returned)
        #expect(!sandbox.joinPending)
    }

    @Test("After signing out and in, the personal household returning first does not end the wait")
    func personalHouseholdReturnsFirst() async throws {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        let id = UUID()
        let (controller, shared) = try joined(sandbox, id: id)
        let personal = try #require(try controller.container.viewContext
            .fetch(Household.fetchRequest()).first { $0 != shared })
        try purge(shared, personal, from: controller)
        await deliverImport()
        #expect(controller.activeHouseholdWasAutoCreated)

        let reimported = try insert(shared: false, into: controller)
        await deliverImport()
        #expect(controller.activeHousehold == reimported)
        #expect(sandbox.joinPending, "adoption must not end the wait")

        let returned = try insert(id, shared: true, into: controller)
        await deliverImport()
        #expect(controller.activeHousehold == returned)
    }

    @Test("A new join survives the household just left lingering and then being purged")
    func joinWhileLeftHouseholdLingers() async throws {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        let (controller, left) = try joined(sandbox)
        controller.activatePersonalHousehold()
        controller.awaitSharedHousehold()   // accepting the next invitation
        #expect(controller.activeHousehold == left, "the lingering rows are all there is yet")

        try purge(left, from: controller)
        await deliverImport()
        let next = try insert(shared: true, into: controller)
        await deliverImport()

        #expect(controller.activeHousehold == next)
        #expect(!sandbox.joinPending)
    }

    @Test("Leaving does not re-join a household that lingers")
    func leavingStaysLeft() async throws {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        let (controller, left) = try joined(sandbox)

        controller.activatePersonalHousehold()
        await deliverImport()
        #expect(controller.activeHousehold != left)
        #expect(!sandbox.joinPending)

        try purge(left, from: controller)
        await deliverImport()
        #expect(!sandbox.joinPending)
        #expect(try sandbox.launch().activeHousehold.id == controller.activeHousehold.id)
    }

    @Test("A wait still pending at quit resumes at the next launch")
    func pendingJoinSurvivesRelaunch() async throws {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.launch().awaitSharedHousehold()
        #expect(sandbox.joinPending)

        let relaunched = try sandbox.launch()
        let shared = try insert(shared: true, into: relaunched)
        await deliverImport()

        #expect(relaunched.activeHousehold == shared)
        #expect(!sandbox.joinPending)
    }

    @Test("Losing a personal household does not start waiting for a shared one")
    func losingPersonalHouseholdDoesNotWait() async throws {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        let controller = try sandbox.launch()
        let original = try #require(controller.activeHousehold)
        let other = try insert(shared: false, into: controller)

        try purge(original, from: controller)
        await deliverImport()
        #expect(controller.activeHousehold == other)
        #expect(!sandbox.joinPending)

        _ = try insert(shared: true, into: controller)
        await deliverImport()
        #expect(controller.activeHousehold == other)
    }
}
