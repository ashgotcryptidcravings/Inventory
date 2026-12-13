import CloudKit
import SwiftUI

@main
struct InventoryApp: App {
    @StateObject private var store: InventoryStore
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
        _store = StateObject(wrappedValue: store)
        _sync = StateObject(wrappedValue: CloudSync(store: store))
    }

    var body: some Scene {
        WindowGroup {
            #if os(macOS)
            ContentView()
                .environmentObject(store)
                .environmentObject(scanner)
                .environmentObject(sync)
                .frame(minWidth: 900, minHeight: 560)
                .preferredColorScheme(.dark)
            #else
            NavigationStack {
                ContentView()
                    .navigationTitle("Inventory")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .environmentObject(store)
            .environmentObject(scanner)
            .environmentObject(sync)
            .preferredColorScheme(.dark)
            #endif
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { sync.syncNow() }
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
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.registerForRemoteNotifications()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            NotificationCenter.default.post(name: .cloudKitChanged, object: nil)
        }
    }
}
#else
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            NotificationCenter.default.post(name: .cloudKitChanged, object: nil)
            // Give the sync a moment to run before iOS suspends the app again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { completionHandler(.newData) }
        } else {
            completionHandler(.noData)
        }
    }
}
#endif
