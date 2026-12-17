import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

struct InventoryDataView: View {
    @EnvironmentObject var store: InventoryStore
    @EnvironmentObject var sync: CloudSync
    @Environment(\.dismiss) private var dismiss
    @State private var export: InventoryBackup?
    @State private var exporting = false
    let initialBackup: URL?
    #if os(iOS)
    @State private var importing = false
    #else
    @State private var openedInitialBackup = false
    #endif
    @State private var pending: InventoryBackup?
    @State private var message: String?
    @AppStorage("newItemAlerts") private var alerts = false
    @State private var busy = false
    @State private var choices: [InventoryInvitation] = []
    @State private var selection: InventoryInvitation?
    #if os(iOS)
    @State private var sharing: InventorySharingSheet?
    #else
    @StateObject private var sharePicker = BackupSharePicker()
    #endif

    var body: some View {
        NavigationStackIfNeeded {
            #if os(iOS)
            settingsList
                .navigationTitle("iCloud and Backups")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { done } }
                .sheet(item: $sharing) { $0.environmentObject(sync) }
            #else
            // Keep the list's floating section headers inside their own scroll area.
            VStack(spacing: 0) {
                HStack {
                    Text("iCloud and Backups").font(.headline)
                    Spacer()
                    done
                }
                .padding()
                Divider()
                settingsList.clipped()
            }
            .frame(width: 480, height: 530)
            .backupDropTarget { result in
                guard !busy, pending == nil else { return }
                do { readBackup(try result.get()) }
                catch { message = error.localizedDescription }
            }
            .onAppear {
                if let url = initialBackup, !openedInitialBackup {
                    openedInitialBackup = true
                    readBackup(url)
                }
            }
            #endif
        }
        .fileExporter(isPresented: $exporting, document: export, contentType: .json, defaultFilename: "Inventory") { result in
            export = nil
            do { _ = try result.get(); message = "Backup saved." }
            catch { message = error.localizedDescription }
        }
        #if os(iOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do { readBackup(try result.get()) }
            catch { message = error.localizedDescription }
        }
        #endif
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
            let additions = backup.missing(from: store.items)
            let count = additions.count, archived = additions.filter(\.item.isArchived).count
            Text("Add \(count) items\(archived > 0 ? " (\(archived) to the Archive)" : "") and skip \(backup.entries.count - count) duplicates. New items will sync to the current inventory.")
        }
        .alert(item: $selection) { invitation in
            Alert(title: Text("Combine inventories?"), message: Text(invitation.message),
                  primaryButton: .default(Text("Join and Combine")) { sync.accept(invitation) },
                  secondaryButton: .cancel())
        }
    }

    private var settingsList: some View {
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
            ServerSettings()
            Section("Notifications") {
                Toggle("Changes from other devices", isOn: Binding(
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
                Text("Alerts this device when another device adds, archives, restores or permanently deletes an item, or marks one missing, found, out of stock, restocked or unlabeled. Alerts arrive after a sync and may be delayed.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("Backup • \(store.items.filter { !Taxonomy.isTest($0.classification) }.count) items") {
                Button { exportBackup() } label: { Label("Export All Items…", systemImage: "square.and.arrow.up") }
                    #if os(macOS)
                    .background(BackupSharePicker.Anchor(picker: sharePicker))
                    #endif
                Button(action: chooseBackup) { Label("Import Backup…", systemImage: "square.and.arrow.down") }
                #if os(macOS)
                Text("Drop a .json backup here or onto the inventory grid.")
                    .font(.footnote).foregroundColor(.secondary)
                #endif
                Text("Export shares one JSON file by AirDrop or saves it to a file. It includes all saved and archived items, codes, attributes, stock status and photos, but not test items. Keep it private. Imports skip existing items and codes, including archived ones.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            #if DEBUG && os(macOS)
            Section("Developer") {
                Button("Prepare Development Schema") {
                    perform {
                        try await sync.prepareDevelopmentSchema()
                        message = "Development schema ready. Review and deploy the changes in CloudKit Console."
                    }
                }
                Text("Creates a temporary item and private share in a separate zone, then removes that zone.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            #endif
            if busy { ProgressView() }
            if let message = message ?? sync.sharingError {
                Text(message).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(busy)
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

    private func chooseBackup() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Import Inventory Backup"
        panel.prompt = "Review Backup"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { readBackup(url) }
        #else
        importing = true
        #endif
    }

    private func readBackup(_ url: URL) {
        perform {
            pending = try await Task.detached {
                try InventoryBackup(contentsOf: url)
            }.value
        }
    }

    /// Writes the backup off the main thread, then opens the share sheet or menu.
    private func exportBackup() {
        perform {
            let backup = try InventoryBackup(store: store)
            let url = try await Task.detached { try backup.writeForSharing() }.value
            #if os(iOS)
            BackupShareSheet.present(url) { completed, error in
                InventoryBackup.removeSharedFiles()
                if let error = error { message = error.localizedDescription }
                else if completed { message = "Backup exported." }
            }
            #else
            sharePicker.show(url) { outcome in
                // AirDrop can still be reading a shared file; the next export clears it.
                switch outcome {
                case .save:
                    InventoryBackup.removeSharedFiles()
                    export = backup
                    exporting = true
                case .shared: message = "Backup exported."
                case .cancelled: InventoryBackup.removeSharedFiles()
                case .failed(let error):
                    InventoryBackup.removeSharedFiles()
                    message = error.localizedDescription
                }
            }
            #endif
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = nil
        Task { @MainActor in
            do { try await action() }
            catch { message = CloudSync.userMessage(for: error) }
            busy = false
        }
    }
}

extension CloudSync.Status {
    var symbol: String {
        switch self {
        case .off: return "icloud.slash"
        case .noAccount: return "person.crop.circle.badge.exclamationmark"
        case .syncing: return "arrow.triangle.2.circlepath"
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
