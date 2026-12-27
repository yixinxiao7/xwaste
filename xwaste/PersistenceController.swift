import CoreData
import CloudKit
import Combine

/// Wraps `NSPersistentCloudKitContainer` — the CloudKit-capable container type —
/// with the private store mirroring to the app's CloudKit container and a
/// second store at `.shared` scope for accepted households. The app must stay
/// fully usable with no iCloud account: store loading succeeds locally either
/// way, and mirroring simply stays idle.
final class PersistenceController: ObservableObject {
    static let shared = PersistenceController()

    static let cloudKitContainerIdentifier = "iCloud.com.yixinxiao.nomorewaste"
    private static let activeHouseholdIDKey = "activeHouseholdID"
    private static let autoCreatedKey = "activeHouseholdWasAutoCreated"
    private static let pendingShareJoinKey = "pendingShareJoin"

    let container: NSPersistentCloudKitContainer
    private let inMemory: Bool
    private let defaults: UserDefaults

    /// The `.private`-scope store holding the personal household.
    private(set) var privatePersistentStore: NSPersistentStore?
    /// The `.shared`-scope store where accepted households arrive; nil for
    /// in-memory stacks. `activeHousehold` resolution checks it so joining a
    /// household only changes what `activeHousehold` points at, not any fetch.
    private(set) var sharedPersistentStore: NSPersistentStore?

    /// Loaded exactly once and handed to every container. `init(name:)` would
    /// load a *new* `NSManagedObjectModel` per instance, and two loaded models
    /// declaring the same entities make Core Data unable to map an entity to
    /// its managed-object subclass ("Failed to find a unique match…"), which
    /// throws as soon as a second stack exists — previews plus the app, or one
    /// per unit test.
    private static let managedObjectModel: NSManagedObjectModel = {
        guard let url = Bundle(for: GroceryItem.self).url(forResource: "XWaste", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: url) else {
            fatalError("Missing XWaste managed object model")
        }
        return model
    }()

    /// `storeDirectory` and `defaults` are for tests: a directory gives both
    /// stores, private and shared, as plain SQLite files with no CloudKit.
    init(inMemory: Bool = false, storeDirectory: URL? = nil, defaults: UserDefaults = .standard) {
        self.inMemory = inMemory
        self.defaults = defaults
        container = NSPersistentCloudKitContainer(name: "XWaste",
                                                  managedObjectModel: Self.managedObjectModel)

        guard let privateDescription = container.persistentStoreDescriptions.first else {
            fatalError("Missing persistent store description")
        }
        var sharedStoreURL: URL?
        if inMemory {
            privateDescription.url = URL(fileURLWithPath: "/dev/null")
            privateDescription.cloudKitContainerOptions = nil
        } else {
            // The store files keep their pre-rename (NoMoreWaste) filenames:
            // the model name default would be XWaste.sqlite, which existing
            // installs don't have — switching would strand their local data.
            let directory = storeDirectory ?? privateDescription.url!.deletingLastPathComponent()
            privateDescription.url = directory.appendingPathComponent("NoMoreWaste.sqlite")
            // History tracking and remote-change notifications must be on from
            // the first release; retrofitting them after data exists is painful.
            privateDescription.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            privateDescription.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            let privateOptions = NSPersistentCloudKitContainerOptions(
                containerIdentifier: Self.cloudKitContainerIdentifier
            )
            privateOptions.databaseScope = .private
            privateDescription.cloudKitContainerOptions = storeDirectory == nil ? privateOptions : nil

            // Second store at .shared scope in its own SQLite file, so accepted
            // households mirror alongside — never into — the private data.
            // Fetches see both stores; the activeHousehold predicate keeps the
            // two households from ever appearing merged.
            let url = privateDescription.url!.deletingLastPathComponent()
                .appendingPathComponent("NoMoreWaste-shared.sqlite")
            let sharedDescription = NSPersistentStoreDescription(url: url)
            sharedDescription.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            sharedDescription.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            let sharedOptions = NSPersistentCloudKitContainerOptions(
                containerIdentifier: Self.cloudKitContainerIdentifier
            )
            sharedOptions.databaseScope = .shared
            sharedDescription.cloudKitContainerOptions = storeDirectory == nil ? sharedOptions : nil
            container.persistentStoreDescriptions.append(sharedDescription)
            sharedStoreURL = url
        }

        container.loadPersistentStores { _, error in
            if let error {
                fatalError("Failed to load persistent store: \(error)")
            }
        }
        if let privateURL = privateDescription.url {
            privatePersistentStore = container.persistentStoreCoordinator.persistentStore(for: privateURL)
        }
        if let sharedStoreURL {
            sharedPersistentStore = container.persistentStoreCoordinator.persistentStore(for: sharedStoreURL)
        }
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        container.viewContext.automaticallyMergesChangesFromParent = true
        if !inMemory, defaults.bool(forKey: Self.autoCreatedKey) {
            activeHouseholdWasAutoCreated = true
        }
        activeHousehold = resolveActiveHousehold()
        observeForDeletion()
        // A previously-provisional choice may be resolvable already, or only
        // once the next import lands.
        adoptSyncedHouseholdIfPresent()
        observeForAdoption()
        // Still waiting for a shared household when the app was last quit.
        if !inMemory, defaults.bool(forKey: Self.pendingShareJoinKey) {
            activateSharedHouseholdWhenAvailable()
        }
    }

    /// In-memory variant for SwiftUI previews, seeded with a few items.
    static let preview: PersistenceController = {
        let controller = PersistenceController(inMemory: true)
        let context = controller.container.viewContext
        let household: Household = controller.activeHousehold
        GroceryItem.create(name: "Broccoli", quantity: 1, location: .shoppingList, household: household, in: context)
        GroceryItem.create(name: "Milk", quantity: 2, location: .shoppingList, household: household, in: context)
        GroceryItem.create(name: "Onion", quantity: 3, location: .atHome, household: household, in: context)
        RecipeStore.create(name: "Onion Soup", summary: "Simple and savory.", imageData: nil,
                           ingredients: [RecipeIngredientDraft(name: "Onion", quantity: 2)],
                           steps: [RecipeStepDraft(text: "Slice the onions."),
                                   RecipeStepDraft(text: "Simmer and serve.")],
                           household: household, context: context)
        try? context.save()
        return controller
    }()

    // MARK: - Active household

    /// The household every item fetch in the app scopes to. Only what this
    /// points at changes when the user joins or leaves a shared household.
    /// Set once in init, before anything can read it.
    @Published private(set) var activeHousehold: Household!

    /// True when `activeHousehold` is one this install invented because the
    /// local store was empty at launch — not one the user has ever used. A
    /// fresh install on a second device always hits this: Core Data has
    /// nothing yet, CloudKit has not imported yet, so a household gets created
    /// that the real data will never belong to. Until an import proves
    /// otherwise, that choice stays provisional.
    private(set) var activeHouseholdWasAutoCreated = false

    private var householdAdoptionObserver: (any NSObjectProtocol)?
    private var householdDeletionObserver: (any NSObjectProtocol)?

    func activate(_ household: Household) {
        activeHousehold = household
        activeHouseholdWasAutoCreated = false
        persistAutoCreatedFlag()
        persistActiveHouseholdID(household)
    }

    /// Back to the personal (private-store) household after leaving a shared one.
    func activatePersonalHousehold() {
        // A join still waiting for its import must not pull the user back in.
        stopObservingForSharedHousehold()
        persistPendingShareJoin(false)

        let request = Household.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let households = (try? container.viewContext.fetch(request)) ?? []
        if let personal = households.first(where: { $0.objectID.persistentStore !== sharedPersistentStore }) {
            activate(personal)
            return
        }
        // Adoption can delete an invitee's empty provisional household, leaving
        // nothing to go back to. Not provisional: that could re-adopt the
        // household just left, which lingers in the local mirror.
        let household = makeHousehold()
        if let privatePersistentStore {
            container.viewContext.assign(household, to: privatePersistentStore)
        }
        try? container.viewContext.save()
        activate(household)
    }

    // MARK: - Invitation acceptance

    /// Why the last invitation could not be accepted; cleared when its banner is dismissed.
    @Published var joinError: String?

    private var remoteChangeObserver: (any NSObjectProtocol)?

    /// Called from the app and scene delegates when the user opens an invitation.
    func acceptShareInvitation(_ metadata: CKShare.Metadata) {
        guard let sharedStore = sharedPersistentStore else { return }
        container.acceptShareInvitations(from: [metadata], into: sharedStore) { _, error in
            if let error {
                print("Share acceptance failed: \(error)")
                // Short: the banner showing it has two lines.
                let message = "Couldn’t join: \(error.localizedDescription)"
                Task { @MainActor in
                    PersistenceController.shared.joinError = message
                }
                return
            }
            Task { @MainActor in
                PersistenceController.shared.awaitSharedHousehold()
            }
        }
    }

    /// Remembers that a shared household is due, then waits for it: after an
    /// invitation is accepted, or after the active shared one goes missing.
    func awaitSharedHousehold() {
        persistPendingShareJoin(true)
        activateSharedHouseholdWhenAvailable()
    }

    /// The shared household arrives with the first import after acceptance;
    /// switch to it as soon as it exists so the participant sees the shared
    /// list and inventory rather than their own former local data.
    func activateSharedHouseholdWhenAvailable() {
        guard !activateSharedHouseholdIfPresent(), remoteChangeObserver == nil else { return }
        remoteChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main
        ) { [weak self] _ in
            // Never `.shared` here: this is also set up from inside `init`.
            let controller = self
            Task { @MainActor in
                if controller?.activateSharedHouseholdIfPresent() == true {
                    controller?.stopObservingForSharedHousehold()
                }
            }
        }
    }

    private func stopObservingForSharedHousehold() {
        if let remoteChangeObserver {
            NotificationCenter.default.removeObserver(remoteChangeObserver)
            self.remoteChangeObserver = nil
        }
    }

    /// Set while a shared household is due: accepted but not imported yet, or
    /// gone missing and possibly coming back. It has to survive a quit, as the
    /// persisted personal household would otherwise win every later launch.
    /// Cleared once a shared household is activated, or on leaving.
    private func persistPendingShareJoin(_ pending: Bool) {
        guard !inMemory else { return }
        defaults.set(pending, forKey: Self.pendingShareJoinKey)
    }

    @discardableResult
    private func activateSharedHouseholdIfPresent() -> Bool {
        guard let sharedStore = sharedPersistentStore else { return false }
        let request = Household.fetchRequest()
        let households = (try? container.viewContext.fetch(request)) ?? []
        guard let shared = households.first(where: { $0.objectID.persistentStore === sharedStore }) else {
            return false
        }
        activate(shared)
        persistPendingShareJoin(false)
        return true
    }

    /// Swaps a provisionally-created household for the real one as soon as
    /// CloudKit delivers it. Without this a second device shows an empty list
    /// forever: its own empty household stays active while the household that
    /// actually owns the items sits unreferenced in the same store.
    @discardableResult
    func adoptSyncedHouseholdIfPresent() -> Bool {
        // The same import can deliver another household and remove ours, and
        // the two observers run in no guaranteed order.
        restoreActiveHouseholdIfDeleted()
        guard activeHouseholdWasAutoCreated, let current = activeHousehold else { return false }
        let context = container.viewContext
        let request = Household.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let households = (try? context.fetch(request)) ?? []
        guard let adopted = households.first(where: { $0 != current }) else { return false }

        // Only abandon our own household if nothing was added to it in the
        // meantime; a user who added items before the first import finished
        // keeps them rather than having them stranded.
        guard isEmpty(current, in: context) else { return false }

        activate(adopted)
        context.delete(current)
        try? context.save()
        stopObservingForAdoption()
        return true
    }

    /// Deleting a household cascades to everything in it, so any content at
    /// all keeps it. A failed count reads as content.
    private func isEmpty(_ household: Household, in context: NSManagedObjectContext) -> Bool {
        let predicate = NSPredicate(format: "household == %@", household)
        let items = GroceryItem.fetchRequest()
        items.predicate = predicate
        let recipes = Recipe.fetchRequest()
        recipes.predicate = predicate
        return (try? context.count(for: items)) == 0 && (try? context.count(for: recipes)) == 0
    }

    // MARK: - Losing the active household

    /// The owner stopping sharing, or iCloud data being purged on sign-out,
    /// removes the active household while the app is running. Without this,
    /// views and adds keep acting on a dead object until relaunch.
    @discardableResult
    func restoreActiveHouseholdIfDeleted() -> Bool {
        guard let current = activeHousehold else { return false }
        if current.managedObjectContext != nil && !current.isDeleted {
            // An import can remove the row before the view context hears of it.
            let request = Household.fetchRequest()
            request.predicate = NSPredicate(format: "SELF == %@", current)
            // A fetch error is not evidence of deletion.
            guard (try? container.viewContext.count(for: request)) == 0 else { return false }
        }
        // A lost shared household may only be gone for now (iCloud signed out,
        // or purged ahead of a re-import), and there is no picker to get back.
        let lostShared = sharedPersistentStore != nil
            && current.objectID.persistentStore === sharedPersistentStore
        // Resolution only ever sets this, so clear it first. It stays set if a
        // household has to be created, so a later import can replace it.
        activeHouseholdWasAutoCreated = false
        persistAutoCreatedFlag()
        activeHousehold = resolveActiveHousehold()
        observeForAdoption()
        // Only one household is shared at a time, so whichever shared one
        // shows up next is the right one.
        if lostShared {
            awaitSharedHousehold()
        }
        return true
    }

    private func observeForDeletion() {
        guard !inMemory else { return }
        householdDeletionObserver = NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main
        ) { [weak self] _ in
            let controller = self
            Task { @MainActor in controller?.restoreActiveHouseholdIfDeleted() }
        }
    }

    private func observeForAdoption() {
        guard !inMemory, activeHouseholdWasAutoCreated, householdAdoptionObserver == nil else { return }
        householdAdoptionObserver = NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.adoptSyncedHouseholdIfPresent() }
        }
    }

    private func stopObservingForAdoption() {
        if let householdAdoptionObserver {
            NotificationCenter.default.removeObserver(householdAdoptionObserver)
            self.householdAdoptionObserver = nil
        }
    }

    /// Launch resolution: the persisted choice wins (so the active household
    /// never flips when a sync arrives mid-session), then a household living in
    /// the shared store (an accepted invitation), then the personal one —
    /// created on first launch with no prompt or setup step.
    private func resolveActiveHousehold() -> Household {
        let context = container.viewContext
        let request = Household.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        let households = (try? context.fetch(request)) ?? []

        if !inMemory,
           let persistedID = defaults.string(forKey: Self.activeHouseholdIDKey),
           let persisted = households.first(where: { $0.id?.uuidString == persistedID }) {
            return persisted
        }
        if let sharedStore = sharedPersistentStore,
           let joined = households.first(where: { $0.objectID.persistentStore === sharedStore }) {
            persistActiveHouseholdID(joined)
            return joined
        }
        if let personal = households.first {
            persistActiveHouseholdID(personal)
            return personal
        }

        // No explicit store needed: Core Data files new objects in the first
        // store that can hold them, and the private one is loaded first.
        let household = makeHousehold()
        try? context.save()
        activeHouseholdWasAutoCreated = true
        persistAutoCreatedFlag()
        persistActiveHouseholdID(household)
        return household
    }

    private func makeHousehold() -> Household {
        let household = Household(context: container.viewContext)
        household.id = UUID()
        household.createdAt = Date()
        return household
    }

    private func persistActiveHouseholdID(_ household: Household) {
        guard !inMemory else { return }
        defaults.set(household.id?.uuidString, forKey: Self.activeHouseholdIDKey)
    }

    /// The provisional flag has to survive relaunches: the first import can
    /// easily land after the app has been quit and reopened.
    private func persistAutoCreatedFlag() {
        guard !inMemory else { return }
        defaults.set(activeHouseholdWasAutoCreated, forKey: Self.autoCreatedKey)
    }

    // MARK: - CloudKit schema

    #if DEBUG
    /// Pushes the model to the CloudKit **development** environment. Opt-in
    /// only: launch once with the PUSH_CK_SCHEMA=1 environment variable after
    /// the team is set up in Xcode. Wrapped in DEBUG so it cannot exist in a
    /// shipping build.
    func pushCloudKitDevelopmentSchema() {
        do {
            try container.initializeCloudKitSchema(options: [])
            print("CloudKit development schema push succeeded")
        } catch {
            print("CloudKit schema push failed: \(error)")
        }
    }
    #endif
}
