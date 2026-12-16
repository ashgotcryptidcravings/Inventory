import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

struct InventoryDataView: View {
    @EnvironmentObject var store: InventoryStore
    @EnvironmentObject var sync: CloudSync
    @Environment(\.dismiss) private var dismiss
    @State private var export: InventoryBackup?
    @State private var exporting = false
    @State private var importing = false
    @State private var pending: InventoryBackup?
    @State private var message: String?
    @AppStorage("newItemAlerts") private var alerts = false
    @State private var busy = false
    @State private var choices: [InventoryInvitation] = []
    @State private var selection: InventoryInvitation?
    #if os(iOS)
    @State private var sharing: InventorySharingSheet?
    #endif

    var body: some View {
        NavigationStackIfNeeded {
            List {
                Section(sync.isParticipant ? "Shared inventory" : "My inventory") {
                    Label(sync.status.text, systemImage: sync.status.symbol)
                        .foregroundColor(sync.status.color)
                    Button("Sync Now") { sync.syncNow() }
                        .disabled(sync.container == nil || sync.status == .syncing)
                    if !sync.isParticipant && sync.container != nil {
                        sharingActions
                    }
                }
                Section("Notifications") {
                    Toggle("New items from other devices", isOn: Binding(
                        get: { alerts },
                        set: { enabled in
                            guard enabled else { alerts = false; return }
                            perform {
                                alerts = try await UNUserNotificationCenter.current()
                                    .requestAuthorization(options: [.alert, .sound])
                                if !alerts { message = "Allow notifications for Inventory in Settings." }
                            }
                        }
                    ))
                }
                Section("Backup • \(store.items.count) items") {
                    Button { exportBackup() } label: { Label("Export All Items…", systemImage: "square.and.arrow.up") }
                    Button { importing = true } label: { Label("Import Backup…", systemImage: "square.and.arrow.down") }
                    Text("The JSON file includes all saved items, codes, attributes and photos. Keep it private. Imports skip existing items and codes.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if busy { ProgressView() }
                if let message = message ?? sync.sharingError {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(busy)
            #if os(iOS)
            .navigationTitle("iCloud and Backups")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { done } }
            .sheet(item: $sharing) { $0.environmentObject(sync) }
            #else
            .frame(width: 480, height: 470)
            .safeAreaInset(edge: .top) {
                HStack {
                    Text("iCloud and Backups").font(.headline)
                    Spacer()
                    done
                }.padding()
            }
            #endif
        }
        .fileExporter(isPresented: $exporting, document: export, contentType: .json, defaultFilename: "Inventory") { result in
            export = nil
            do { _ = try result.get(); message = "Backup saved." }
            catch { message = error.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                perform {
                    pending = try await Task.detached {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try InventoryBackup(data: Data(contentsOf: url, options: .mappedIfSafe))
                    }.value
                }
            } catch { message = error.localizedDescription }
        }
        .confirmationDialog("Import saved items?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { backup in
            Button("Import Missing Items") {
                do {
                    let count = try store.restore(backup)
                    message = "Added \(count). Skipped \(backup.entries.count - count) duplicates."
                } catch { message = error.localizedDescription }
            }
        } message: { backup in
            Text("This file contains \(backup.entries.count) items. New items will sync to the current inventory.")
        }
        .alert(item: $selection) { invitation in
            Alert(title: Text("Combine inventories?"), message: Text(invitation.message),
                  primaryButton: .default(Text("Join and Combine")) { sync.accept(invitation) },
                  secondaryButton: .cancel())
        }
    }

    private var done: some View {
        Button("Done") { sync.sharingError = nil; dismiss() }.keyboardShortcut(.defaultAction)
    }

    @ViewBuilder private var sharingActions: some View {
        #if os(iOS)
        Button { perform { sharing = try await sync.sharingSheet() } } label: {
            Label("Share or Manage Inventory…", systemImage: "person.2")
        }
        .disabled(sync.status == .syncing)
        Text("Invite people to view, edit and delete all current and future items.")
            .font(.footnote).foregroundColor(.secondary)
        #endif
        Button("Find Shared Inventories") {
            perform {
                choices = try await sync.availableInventories()
                if choices.isEmpty { message = "No shared inventories found. Open your invitation link first." }
            }
        }
        ForEach(choices) { choice in
            Button("Join inventory shared by \(choice.owner)…") { selection = choice }
        }
    }

    private func exportBackup() {
        do {
            export = try InventoryBackup(store: store)
            exporting = true
        } catch { message = error.localizedDescription }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = nil
        Task { @MainActor in
            do { try await action() }
            catch { message = error.localizedDescription }
            busy = false
        }
    }
}

extension CloudSync.Status {
    var symbol: String {
        switch self {
        case .off: return "icloud.slash"
        case .noAccount: return "person.crop.circle.badge.exclamationmark"
        case .syncing: return "arrow.triangle.2.circlepath.icloud"
        case .upToDate: return "checkmark.icloud"
        case .failed: return "exclamationmark.icloud"
        }
    }

    var color: Color {
        switch self {
        case .upToDate: return .primary
        case .syncing: return .accentColor
        case .failed, .noAccount: return .orange
        case .off: return .secondary
        }
    }

    var text: String {
        switch self {
        case .off(let reason): return "iCloud sync is off. \(reason)"
        case .noAccount: return "Sign in to iCloud to sync your inventory."
        case .syncing: return "Syncing with iCloud…"
        case .upToDate(let date):
            return "Synced with iCloud at \(date.formatted(date: .omitted, time: .shortened))."
        case .failed(let reason): return "iCloud sync problem: \(reason)"
        }
    }
}
