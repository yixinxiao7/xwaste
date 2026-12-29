import SwiftUI
import CoreData
import CloudKit
#if os(iOS)
import UIKit
#endif

@main
struct XWasteApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    @StateObject private var persistence = LaunchSupport.makePersistenceController()

    init() {
        #if DEBUG
        // Opt-in CloudKit development schema push (task 3.4): run once with
        // PUSH_CK_SCHEMA=1 in the scheme environment after signing is set up.
        if ProcessInfo.processInfo.environment["PUSH_CK_SCHEMA"] == "1" {
            PersistenceController.shared.pushCloudKitDevelopmentSchema()
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootTabView(persistence: persistence)
                .environment(\.managedObjectContext, persistence.container.viewContext)
        }
        #if os(macOS)
        // Tall and narrow, like the two-tab layout it holds. No scene
        // re-architecture beyond this.
        .defaultSize(width: 480, height: 720)
        #endif
    }
}

struct RootTabView: View {
    @ObservedObject var persistence: PersistenceController

    var body: some View {
        let household = persistence.activeHousehold!
        TabView {
            NavigationStack { ShoppingListView(household: household) }
                .joinErrorBanner(persistence)
                .tabItem { Label("Shopping List", systemImage: "cart") }
            NavigationStack { HomeInventoryView(household: household) }
                .joinErrorBanner(persistence)
                .tabItem { Label("At Home", systemImage: "house") }
            NavigationStack { RecipesView(household: household) }
                .joinErrorBanner(persistence)
                .tabItem { Label("Recipes", systemImage: "book") }
        }
        // Joining or leaving a household swaps every fetch to the new scope.
        .id(household.objectID)
        #if os(macOS)
        // The floor at which the tab bar, toolbar buttons, rows, and steppers
        // all stay visible and operable.
        .frame(minWidth: 480, idealWidth: 480, minHeight: 520, idealHeight: 720)
        #endif
    }
}

private extension View {
    /// Not an alert: presenting one dismisses any open sheet and loses what was
    /// typed there. Applied inside each tab so it never covers the tab bar, and
    /// stacked below the content rather than inset, because an inset does not
    /// reach into a `NavigationStack` and would hide the tab's undo banner.
    func joinErrorBanner(_ persistence: PersistenceController) -> some View {
        VStack(spacing: 0) {
            self
            if let message = persistence.joinError {
                UndoBannerView(message: message) { persistence.joinError = nil }
            }
        }
    }
}

#if os(iOS)
/// SwiftUI has no native hook for CloudKit share acceptance, so a minimal app
/// delegate routes it in. Scene-based apps get the callback on the *scene*
/// delegate, which the app delegate has to install; the app-level variant is
/// kept as a fallback for pre-scene delivery paths.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    func application(_ application: UIApplication,
                     userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        PersistenceController.shared.acceptShareInvitation(cloudKitShareMetadata)
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    /// An invitation that launches a terminated app arrives here, not in the
    /// callback below. No window is created: SwiftUI owns it.
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        if let metadata = connectionOptions.cloudKitShareMetadata {
            PersistenceController.shared.acceptShareInvitation(metadata)
        }
    }

    func windowScene(_ windowScene: UIWindowScene,
                     userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        PersistenceController.shared.acceptShareInvitation(cloudKitShareMetadata)
    }
}
#elseif os(macOS)
/// The Mac has no scene delegate; the invitation arrives on the app delegate.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication,
                     userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        PersistenceController.shared.acceptShareInvitation(metadata)
    }
}
#endif

#Preview {
    RootTabView(persistence: PersistenceController.preview)
        .environment(\.managedObjectContext, PersistenceController.preview.container.viewContext)
}
