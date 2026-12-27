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
