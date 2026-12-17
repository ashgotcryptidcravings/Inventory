import CloudKit
import Combine
import SwiftUI
import UserNotifications

/// The owner writes to a private zone. Participants see that same zone in
/// their shared database. Only one destination is active on a device.
@MainActor
final class CloudSync: ObservableObject {
    static let containerID = "iCloud.com.Foundation.Inventory"

    enum Status: Equatable {
        case off(String)          // not configured / no entitlement
        case noAccount            // not signed in to iCloud
        case syncing
        case upToDate(Date)
        case failed(String)
    }

    @Published private(set) var status: Status = .off("Starting…")

    private let store: InventoryStore
    private(set) var container: CKContainer?
    var isParticipant: Bool { state.sharedOwner != nil }
    private var database: CKDatabase? {
        isParticipant ? container?.sharedCloudDatabase : container?.privateCloudDatabase
    }
    private var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "Inventory", ownerName: state.sharedOwner ?? CKCurrentUserDefaultName)
    }
    @Published var invitation: InventoryInvitation?
    @Published var sharingError: String?
    private var requestedJoin: InventoryInvitation?
    private static let recordType = "Item"

    var serverRoute: String { (state.account ?? "") + "/" + (state.sharedOwner ?? "") }

    private var state = SyncState()
    private var running = false
    private var again = false
    private var timer: Timer?
    private var foreground = false
    private var retryAfter = Date.distantPast
    private var pushDebounce: DispatchWorkItem?
    private var observers: [AnyCancellable] = []

    // MARK: - Persistent sync state

    struct SyncState: Codable {
        var account: String?
        var sharedOwner: String?
        var changeToken: Data?
        var initialPullComplete: Bool?
        var zoneReady = false
        var subscribed = false
        /// Items with local changes to upload.
        var pending: Set<UUID> = []
        /// Items whose photo changed locally.
        var pendingPhotos: Set<UUID> = []
        /// Items deleted locally, to delete in iCloud.
        var pendingDeletes: Set<UUID> = []
        /// Server "system fields" of each record (lets updates go through cleanly).
        var systemFields: [UUID: Data] = [:]
    }

    private var stateURL: URL { store.folder.appendingPathComponent("CloudSyncState.json") }

    private func persist(_ value: SyncState) throws {
        try JSONEncoder().encode(value).write(to: stateURL, options: .atomic)
    }

    private func saveState() {
        do { try persist(state) }
        catch { status = .failed(error.localizedDescription) }
    }

    // MARK: - Setup

    init(store: InventoryStore, enableCloud: Bool = true) {
        self.store = store
        if FileManager.default.fileExists(atPath: stateURL.path) {
            do {
                state = try JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateURL))
                // Earlier builds persisted success even for failed subscription results.
                if state.account == nil {
                    state.subscribed = false
                    state.zoneReady = false
                }
            } catch {
                status = .off("Could not read the sync destination. Export a backup before resetting the app.")
                return
            }
        } else {
            state.enqueue(store.items)
            saveState()
        }

        store.onLocalChange = { [weak self] change in self?.record(change) }
        guard enableCloud else { return }
        guard Self.hasCloudKitEntitlement() else {
            status = .off("iCloud isn't set up for this build. Add the iCloud capability (CloudKit, container \(Self.containerID)) in Xcode › Signing & Capabilities.")
            return
        }
        container = CKContainer(identifier: Self.containerID)

        NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { [weak self] _ in Task { @MainActor in self?.syncNow() } }
            .store(in: &observers)
        // Fallback in case pushes aren't delivered.
        timer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                if self.foreground && !self.running { self.syncNow() }
            }
        }
        syncNow()
    }

    func phaseChanged(_ phase: ScenePhase) {
        foreground = phase == .active
        if foreground || (phase == .background && (!state.pending.isEmpty || !state.pendingDeletes.isEmpty)) {
            syncNow()
        }
    }

    /// Queues a local edit and uploads it shortly (edits often come in bursts).
    private func record(_ change: InventoryStore.LocalChange) {
        switch change {
        case .saved(let id, let photoChanged):
            // Test objects stay on this device.
            if let item = store.items.first(where: { $0.id == id }), Taxonomy.isTest(item.classification) {
                return
            }
            state.pending.insert(id)
            if photoChanged { state.pendingPhotos.insert(id) }
            state.pendingDeletes.remove(id)
        case .imported(let items):
            state.enqueue(items)
        case .deleted(let id):
            state.pending.remove(id)
            state.pendingPhotos.remove(id)
            state.pendingDeletes.insert(id)
        }
        saveState()
        guard container != nil else { return }
        pushDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in self?.syncNow() } }
        pushDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    // MARK: - Sync

    /// Pulls remote changes, then pushes local ones.
    func syncNow() {
        guard let container = container, Date() >= retryAfter else { return }
        pushDebounce?.cancel()
        if running { again = true; return }
        running = true
        status = .syncing
        let joining = requestedJoin
        requestedJoin = nil
        Task { @MainActor in
            do {
                guard try await container.accountStatus() == .available else {
                    status = .noAccount
                    if joining != nil { sharingError = "Sign in to iCloud and reopen the invitation." }
                    finishRun()
                    return
                }
                let account = try await checkedAccount(container)
                if let joining = joining {
                    try await join(joining, account: account, container: container)
                }
                try await prepare()
                try await pull()
                try await push()
                try await subscribe()
                try persist(state)
                status = .upToDate(Date())
            } catch {
                status = await handle(error)
                if joining != nil { sharingError = Self.userMessage(for: error) }
            }
            finishRun()
        }
    }

    #if os(iOS)
    private var backgroundRequests: [UUID: (UIBackgroundFetchResult) -> Void] = [:]

    func backgroundSync(_ completion: @escaping (UIBackgroundFetchResult) -> Void) {
        guard container != nil, Date() >= retryAfter else { completion(.failed); return }
        let id = UUID()
        backgroundRequests[id] = completion
        // A stalled network request must not outlive the background execution window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.backgroundRequests.removeValue(forKey: id)?(.failed)
        }
        syncNow()
    }
    #endif

    private func finishRun() {
        running = false
        if again { again = false; syncNow(); return }
        #if os(iOS)
        let result: UIBackgroundFetchResult
        if case .upToDate = status { result = .newData } else { result = .failed }
        let completions = backgroundRequests.values
        backgroundRequests.removeAll()
        completions.forEach { $0(result) }
        #endif
    }

    func checkedAccount(_ container: CKContainer) async throws -> String {
        let account = try await container.userRecordID().recordName
        guard state.account == nil || state.account == account else {
            throw SharingProblem("Sign back in to the original iCloud account to sync this inventory.")
        }
        state.account = account
        try persist(state)
        return account
    }

    func accept(_ invitation: InventoryInvitation) {
        guard container != nil else {
            sharingError = "CloudKit is unavailable in this build."
            return
        }
        requestedJoin = invitation
        syncNow()
    }

    /// Switch only between sync runs. Never replay private deletes, tokens or
    /// record change tags into another person's zone.
    private func join(_ invitation: InventoryInvitation, account: String, container: CKContainer) async throws {
        let owner = invitation.zone.ownerName
        guard invitation.zone.zoneName == "Inventory", owner != CKCurrentUserDefaultName,
              owner != account, state.sharedOwner == nil || state.sharedOwner == owner else {
            throw SharingProblem("This invitation cannot be used with the current inventory.")
        }
        if let metadata = invitation.metadata {
            guard metadata.containerIdentifier == Self.containerID,
                  metadata.share.recordID.recordName == CKRecordNameZoneWideShare,
                  metadata.participantPermission == .readWrite else {
                throw SharingProblem("Ask the owner for an editable Inventory invitation.")
            }
            if metadata.participantStatus != .accepted {
                let result = try await container.accept([metadata])
                guard let share = try result[metadata]?.get(), share.recordID.zoneID == invitation.zone else {
                    throw SharingProblem("Unable to accept this invitation. Reopen the link to retry.")
                }
            }
        }
        let shared = container.sharedCloudDatabase
        let share = try await shared.record(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: invitation.zone))
        guard (share as? CKShare)?.currentUserParticipant?.permission == .readWrite else {
            throw SharingProblem("The owner must allow editing before you can combine inventories.")
        }
        guard !isParticipant else { return }
        let next = SyncState.joining(owner: owner, account: account, items: store.items)
        try persist(next)
        state = next
    }

    private func prepare() async throws {
        guard let database = database else { return }
        if !state.zoneReady && !isParticipant {
            _ = try await database.save(CKRecordZone(zoneID: zoneID))
            state.zoneReady = true
            saveState()
        }
    }

    private func subscribe() async throws {
        guard let database = database else { return }
        if !state.subscribed {
            let subscription = CKDatabaseSubscription(subscriptionID: isParticipant ? "inventory-shared-changes" : "inventory-changes")
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            subscription.notificationInfo = info
            _ = try await database.save(subscription)
            state.subscribed = true
            saveState()
        }
    }

    // MARK: Pull

    private func pull() async throws {
        guard let database = database else { return }
        var token = state.changeToken.flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        let notify = token != nil && state.initialPullComplete == true
        var additions: [InventoryItem] = []
        var flagged: [InventoryItem] = []
        var more = true
        while more {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token, resultsLimit: 100)
            let records = try page.modificationResultsByID.values.map { try $0.get().record }
            for record in records {
                let id = UUID(uuidString: record.recordID.recordName)
                let before = id.flatMap { id in store.items.first { $0.id == id } }
                let added = try apply(record)
                guard notify else { continue }
                if let added = added, !Taxonomy.isTest(added.classification) { additions.append(added) }
                let after = id.flatMap { id in store.items.first { $0.id == id } }
                if let change = Self.newlyFlagged(before: before, after: after) { flagged.append(change) }
            }
            for deletion in page.deletions {
                guard let id = UUID(uuidString: deletion.recordID.recordName) else { continue }
                state.systemFields.removeValue(forKey: id)
                // A local restore can race an older deletion in the change feed.
                if state.pending.contains(id) {
                    state.pendingPhotos.insert(id)
                    continue
                }
                try store.applyRemoteDeletion(id)
                state.pendingDeletes.remove(id)
            }
            token = page.changeToken
            state.initialPullComplete = !page.moreComing
            more = page.moreComing
            state.changeToken = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
            try persist(state)
        }
        if !additions.isEmpty && UserDefaults.standard.bool(forKey: "newItemAlerts") {
            do { try await sendAlert(for: additions) }
            catch { sharingError = "Could not show a new item alert. Check notification settings." }
        }
        if !flagged.isEmpty && UserDefaults.standard.bool(forKey: "newItemAlerts") {
            do { try await sendStatusAlert(for: flagged) }
            catch { sharingError = "Could not show a stock alert. Check notification settings." }
        }
    }

    /// An existing item another device just marked missing or out of stock.
    /// Self-echoes and unchanged statuses return nil, as do test objects.
    nonisolated static func newlyFlagged(before: InventoryItem?, after: InventoryItem?) -> InventoryItem? {
        guard let before = before, let after = after, after.itemStatus != nil,
              after.status != before.status, !Taxonomy.isTest(after.classification) else { return nil }
        return after
    }

    private func sendStatusAlert(for items: [InventoryItem]) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Inventory"
        if items.count == 1, let status = items[0].itemStatus {
            let name = items[0].name.isEmpty ? "An item" : items[0].name
            content.body = status == .missing ? "\(name) is missing" : "\(name) is out of stock"
        } else {
            content.body = "\(items.count) items marked missing or out of stock"
        }
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }

    private func sendAlert(for items: [InventoryItem]) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Inventory"
        content.body = items.count > 1 ? "\(items.count) new items added"
            : items[0].name.isEmpty ? "New item added" : "\(items[0].name) was added"
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }

    /// Only an insertion learned from the server is eligible for an alert.
    @discardableResult
    func apply(_ record: CKRecord) throws -> InventoryItem? {
        guard record.recordType == Self.recordType,
              let id = UUID(uuidString: record.recordID.recordName),
              !state.pendingDeletes.contains(id) else { return nil }
        let remote = Self.item(from: record, id: id)
        state.systemFields[id] = Self.systemFields(of: record)
        let existing = store.items.first(where: { $0.id == id })
        if state.pending.contains(id), let local = existing,
           (local.modifiedAt ?? .distantPast) > (remote.modifiedAt ?? .distantPast) {
            return nil
        }
        try store.applyRemote(remote, photo: (record["photo"] as? CKAsset)?.fileURL)
        state.pending.remove(id)
        state.pendingPhotos.remove(id)
        return existing == nil ? remote : nil
    }

    // MARK: Push

    private func push() async throws {
        guard let database = database else { return }
        for _ in 0..<3 {
            let pending = Array(state.pending.union(state.pendingDeletes))
            if pending.isEmpty { return }
            for start in stride(from: 0, to: pending.count, by: 100) {
                let ids = Set(pending.dropFirst(start).prefix(100))
                // Test objects never upload; drop any that were queued earlier.
                for test in store.items where ids.contains(test.id) && Taxonomy.isTest(test.classification) {
                    state.pending.remove(test.id)
                    state.pendingPhotos.remove(test.id)
                }
                let items = store.items.filter {
                    ids.contains($0.id) && state.pending.contains($0.id) && !Taxonomy.isTest($0.classification)
                }
                let saving = items.map { makeRecord(for: $0, includePhoto: state.pendingPhotos.contains($0.id)) }
                let deleting = ids.intersection(state.pendingDeletes).map {
                    CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID)
                }
                guard !saving.isEmpty || !deleting.isEmpty else { continue }
                let result = try await database.modifyRecords(saving: saving, deleting: deleting,
                                                              savePolicy: .ifServerRecordUnchanged, atomically: false)
                var failure: Error?
                for (item, record) in zip(items, saving) {
                    do {
                        guard let saved = try result.saveResults[record.recordID]?.get() else {
                            throw SharingProblem("iCloud did not confirm a save.")
                        }
                        state.systemFields[item.id] = Self.systemFields(of: saved)
                        // Don't acknowledge an edit made during this request.
                        if store.items.first(where: { $0.id == item.id }) == item {
                            state.pending.remove(item.id)
                            state.pendingPhotos.remove(item.id)
                        }
                    } catch let error as CKError where error.code == .serverRecordChanged {
                        try apply(try await database.record(for: record.recordID))
                    } catch { failure = error }
                }
                for recordID in deleting {
                    guard let id = UUID(uuidString: recordID.recordName) else { continue }
                    do {
                        guard let outcome = result.deleteResults[recordID] else {
                            throw SharingProblem("iCloud did not confirm a deletion.")
                        }
                        try outcome.get()
                    } catch let error as CKError where error.code == .unknownItem {
                        // Already deleted.
                    } catch { failure = error; continue }
                    state.pendingDeletes.remove(id)
                    state.systemFields.removeValue(forKey: id)
                }
                try persist(state)
                if let failure = failure { throw failure }
            }
        }
        if !state.pending.isEmpty || !state.pendingDeletes.isEmpty {
            throw SharingProblem("Some edits are still pending. Sync again to retry.")
        }
    }

    // MARK: - Records ⇄ items

    private func makeRecord(for item: InventoryItem, includePhoto: Bool) -> CKRecord {
        let record: CKRecord
        if let data = state.systemFields[item.id],
           let coder = try? NSKeyedUnarchiver(forReadingFrom: data),
           let restored = CKRecord(coder: coder) {
            coder.finishDecoding()
            record = restored
        } else {
            record = CKRecord(recordType: Self.recordType,
                              recordID: CKRecord.ID(recordName: item.id.uuidString, zoneID: zoneID))
        }
        Self.fill(record, from: item)
        if includePhoto {
            let file = store.imageURL(for: item.id)
            record["photo"] = item.hasImage && FileManager.default.fileExists(atPath: file.path)
                ? CKAsset(fileURL: file) : nil
        }
        return record
    }

    private static func fill(_ record: CKRecord, from item: InventoryItem) {
        record["name"] = item.name
        record["loggingDate"] = item.loggingDate
        record["manufacturer"] = item.manufacturer
        record["averageWorth"] = item.averageWorth
        record["stockAmount"] = item.stockAmount
        record["details"] = item.details
        record["barcode"] = item.barcode
        record["codeType"] = item.codeType
        record["classification"] = item.classification
        record["attributes"] = item.attributes.flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
        record["modifiedAt"] = item.modifiedAt ?? Date()
        record["status"] = item.status
    }

    private static func item(from record: CKRecord, id: UUID) -> InventoryItem {
        var item = InventoryItem()
        item.id = id
        item.name = record["name"] as? String ?? ""
        item.loggingDate = record["loggingDate"] as? Date ?? Date()
        item.manufacturer = record["manufacturer"] as? String ?? ""
        item.averageWorth = record["averageWorth"] as? Double
        item.stockAmount = (record["stockAmount"] as? NSNumber)?.intValue
        item.details = record["details"] as? String ?? ""
        item.barcode = record["barcode"] as? String
        item.codeType = record["codeType"] as? String
        item.classification = record["classification"] as? String
        item.attributes = (record["attributes"] as? String)
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        item.modifiedAt = record["modifiedAt"] as? Date
        item.status = record["status"] as? String
        item.hasImage = record["photo"] != nil
        return item
    }

    private static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    #if DEBUG && os(macOS)
    /// Exercise every field, including optional ones, and CloudKit's system share
    /// type without touching the actual inventory or inviting anyone.
    static func schemaSample(zone: CKRecordZone.ID, photo: URL) -> CKRecord {
        let item = InventoryItem(name: "Schema sample", manufacturer: "Example", averageWorth: 1.5,
                                 stockAmount: 1, details: "Temporary", hasImage: true,
                                 barcode: "000123", codeType: "code128", classification: "other",
                                 attributes: ["location": "Sample"], modifiedAt: Date(),
                                 status: ItemStatus.missing.rawValue)
        let id = CKRecord.ID(recordName: item.id.uuidString, zoneID: zone)
        let record = CKRecord(recordType: recordType, recordID: id)
        fill(record, from: item)
        record["photo"] = CKAsset(fileURL: photo)
        return record
    }

    func prepareDevelopmentSchema() async throws {
        guard let database = container?.privateCloudDatabase else {
            throw SharingProblem("Run a signed Debug build with CloudKit enabled.")
        }
        let zone = CKRecordZone(zoneName: "InventorySchema-\(UUID().uuidString)")
        let photo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Temporary schema asset".utf8).write(to: photo)
        defer { try? FileManager.default.removeItem(at: photo) }

        _ = try await database.save(zone)
        do {
            _ = try await database.save(Self.schemaSample(zone: zone.zoneID, photo: photo))
            let share = CKShare(recordZoneID: zone.zoneID)
            share.publicPermission = .none
            share[CKShare.SystemFieldKey.title] = "Inventory"
            _ = try await database.save(share)
        } catch {
            _ = try? await database.deleteRecordZone(withID: zone.zoneID)
            throw error
        }
        _ = try await database.deleteRecordZone(withID: zone.zoneID)
    }
    #endif

    // MARK: - Errors

    nonisolated static func userMessage(for error: Error) -> String {
        let message = error.localizedDescription
        guard message.localizedCaseInsensitiveContains("production schema") else { return message }
        return "The app developer needs to deploy the Item and cloudkit.share record types in CloudKit. Your items remain on this device. Try Sync Now after deployment."
    }


    private func handle(_ error: Error) async -> Status {
        let message = Self.userMessage(for: error)
        guard message == error.localizedDescription, let ckError = error as? CKError else { return .failed(message) }
        switch ckError.code {
        case .notAuthenticated:
            return .noAccount
        case .zoneNotFound, .userDeletedZone:
            if isParticipant {
                return .failed("Shared inventory unavailable. Ask the owner to check access. Your local items are still available.")
            }
            // The zone was removed (e.g. iCloud data reset): start over and re-upload.
            state.zoneReady = false
            state.changeToken = nil
            state.systemFields = [:]
            state.pending = Set(store.items.map(\.id))
            state.pendingPhotos = Set(store.items.filter(\.hasImage).map(\.id))
            saveState()
            return .failed("Inventory zone unavailable. Sync again to recreate it.")
        case .changeTokenExpired:
            state.changeToken = nil
            saveState()
            again = true
            return .syncing
        case .networkUnavailable, .networkFailure:
            return .failed("Offline — changes will sync when you're back online.")
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            let wait = max(1, ckError.retryAfterSeconds ?? 30)
            retryAfter = Date().addingTimeInterval(wait)
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.syncNow() }
            return .failed("iCloud is busy; retrying in \(Int(wait)) s.")
        case .quotaExceeded:
            return .failed("Your iCloud storage is full.")
        case .permissionFailure:
            return .failed("Check your iCloud access and editing permissions. \(ckError.localizedDescription)")
        case .missingEntitlement, .badContainer:
            return .off("iCloud container isn't set up for this app: \(ckError.localizedDescription)")
        default:
            return .failed(ckError.localizedDescription)
        }
    }

    // MARK: - Entitlement check

    /// True if this build is signed with the iCloud (CloudKit) entitlement.
    /// CloudKit throws an uncatchable exception without it, so check first. The
    /// signature (which holds the entitlements) is embedded in the executable.
    nonisolated static func hasCloudKitEntitlement() -> Bool {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        // Built at run time so the key itself never appears in the binary as a literal.
        let key = ["com", "apple", "developer", "icloud-services"].joined(separator: ".")
        return data.range(of: Data(key.utf8)) != nil
    }
}

extension CloudSync.SyncState {
    mutating func enqueue(_ items: [InventoryItem]) {
        // Test objects stay on this device.
        let items = items.filter { !Taxonomy.isTest($0.classification) }
        let ids = items.map(\.id)
        pending.formUnion(ids)
        pendingPhotos.formUnion(items.filter(\.hasImage).map(\.id))
        pendingDeletes.subtract(ids)
    }

    static func joining(owner: String, account: String, items: [InventoryItem]) -> Self {
        var next = Self(account: account, sharedOwner: owner)
        next.enqueue(items)
        return next
    }
}
