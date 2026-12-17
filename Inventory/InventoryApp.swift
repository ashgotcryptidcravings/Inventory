import CloudKit
import SwiftUI
import UserNotifications

@main
struct InventoryApp: App {
    @StateObject private var agents: AgentAccess
    @StateObject private var store: InventoryStore
    @StateObject private var printer: PrintCenter
    @StateObject private var scanner = ScannerManager()
    @StateObject private var sync: CloudSync
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    init() {
        let store = InventoryStore()
        _agents = StateObject(wrappedValue: AgentAccess(store: store))
        _store = StateObject(wrappedValue: store)
        _printer = StateObject(wrappedValue: PrintCenter(store: store))
        let sync = CloudSync(store: store)
        AppDelegate.sync = sync
        _sync = StateObject(wrappedValue: sync)
    }

    var body: some Scene {
        WindowGroup {
            NavigationStackIfNeeded {
                ContentView()
                    #if os(iOS)
                    .navigationTitle("Inventory")
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            }
            .environmentObject(agents)
            .onAppear { agents.activate(sync) }
            .environmentObject(printer)
            .environmentObject(store)
            .environmentObject(scanner)
            .environmentObject(sync)
            .preferredColorScheme(.dark)
            #if os(macOS)
            .frame(minWidth: 900, minHeight: 590)
            #endif
        }
        .onChange(of: scenePhase) { phase in
            sync.phaseChanged(phase)
            if phase == .active { agents.activate(sync) }
        }
        .commands {
            CommandMenu("Scanner") {
                Button("Scan with Camera…") {
                    NotificationCenter.default.post(name: .showCameraScanner, object: nil)
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Pair Scanner…") {
                    NotificationCenter.default.post(name: .showScannerPairing, object: nil)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Configuration Barcodes…") {
                    NotificationCenter.default.post(name: .showScannerConfig, object: nil)
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            }
        }
    }
}

extension Notification.Name {
    static let showScannerPairing = Notification.Name("showScannerPairing")
    static let showScannerConfig = Notification.Name("showScannerConfig")
    static let showCameraScanner = Notification.Name("showCameraScanner")
}

/// Registers for CloudKit's silent pushes and forwards them to CloudSync.
#if os(macOS)
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var sync: CloudSync?

    func application(_ application: NSApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        Self.sync?.invitation = InventoryInvitation.from(metadata)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        NSApplication.shared.registerForRemoteNotifications()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            Self.sync?.syncNow()
        }
    }
}
#else
final class AppDelegate: NSObject, UIApplicationDelegate {
    static weak var sync: CloudSync?

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = InventorySceneDelegate.self
        return configuration
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            guard let sync = Self.sync else { completionHandler(.failed); return }
            sync.backgroundSync(completionHandler)
        } else {
            completionHandler(.noData)
        }
    }
}
#endif

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
