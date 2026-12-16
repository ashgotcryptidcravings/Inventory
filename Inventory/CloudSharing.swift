import CloudKit
import SwiftUI

struct SharingProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct InventoryInvitation: Identifiable {
    let id = UUID()
    let zone: CKRecordZone.ID
    let metadata: CKShare.Metadata?
    let owner: String

    static func from(_ metadata: CKShare.Metadata) -> InventoryInvitation {
        let name = metadata.ownerIdentity.nameComponents.map { PersonNameComponentsFormatter().string(from: $0) }
        return InventoryInvitation(zone: metadata.share.recordID.zoneID, metadata: metadata,
                                   owner: name ?? "the person who invited you")
    }

    var message: String {
        "All items and photos on this device will be combined with the inventory shared by \(owner). Everyone with editing access can change or delete them. Future changes on this device will sync to that inventory."
    }
}

extension CloudSync {
    /// A second device may already have access through its Apple ID.
    func availableInventories() async throws -> [InventoryInvitation] {
        guard let container = container else { return [] }
        _ = try await checkedAccount(container)
        let database = container.sharedCloudDatabase
        let zones = try await database.allRecordZones()
        var invitations: [InventoryInvitation] = []
        for zone in zones where zone.zoneID.zoneName == "Inventory" {
            guard let reference = zone.share,
                  let share = try await database.record(for: reference.recordID) as? CKShare else { continue }
            let name = share.owner.userIdentity.nameComponents.map { PersonNameComponentsFormatter().string(from: $0) }
            invitations.append(InventoryInvitation(zone: zone.zoneID, metadata: nil, owner: name ?? zone.zoneID.ownerName))
        }
        return invitations
    }

    #if os(iOS)
    func sharingSheet() async throws -> InventorySharingSheet {
        guard let container = container, !isParticipant else {
            throw SharingProblem("Only the owner can invite people.")
        }
        _ = try await checkedAccount(container)
        let database = container.privateCloudDatabase
        let zone = CKRecordZone.ID(zoneName: "Inventory", ownerName: CKCurrentUserDefaultName)
        let id = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone)
        let record: CKRecord
        do {
            record = try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            let share = CKShare(recordZoneID: zone)
            share.publicPermission = .none
            share[CKShare.SystemFieldKey.title] = "Inventory"
            record = try await database.save(share)
        }
        guard let share = record as? CKShare else { throw SharingProblem("Unable to load sharing settings.") }
        return InventorySharingSheet(share: share, container: container)
    }
    #endif
}

#if os(iOS)
final class InventorySceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let metadata = connectionOptions.cloudKitShareMetadata { AppDelegate.sync?.invitation = InventoryInvitation.from(metadata) }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        AppDelegate.sync?.invitation = InventoryInvitation.from(cloudKitShareMetadata)
    }
}

struct InventorySharingSheet: UIViewControllerRepresentable, Identifiable {
    let id = UUID()
    let share: CKShare
    let container: CKContainer
    @EnvironmentObject var sync: CloudSync
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UICloudSharingController {
        let controller = UICloudSharingController(share: share, container: container)
        controller.availablePermissions = [.allowPrivate, .allowReadWrite]
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UICloudSharingController, context: Context) {}

    final class Coordinator: NSObject, UICloudSharingControllerDelegate {
        let sheet: InventorySharingSheet
        init(_ sheet: InventorySharingSheet) { self.sheet = sheet }

        func itemTitle(for csc: UICloudSharingController) -> String? { "Inventory" }

        func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) {
            sheet.sync.sharingError = CloudSync.userMessage(for: error)
            sheet.dismiss()
        }

        func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) { sheet.sync.syncNow() }
        func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) {
            sheet.sync.syncNow()
            sheet.dismiss()
        }
    }
}
#endif
