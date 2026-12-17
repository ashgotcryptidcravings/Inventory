import SwiftUI
import CryptoKit
import Security

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class AgentAccess: ObservableObject {
    struct State: Codable {
        var device = UUID()
        var endpoint = ""
        var route = ""
        var hashes = [String: String]()
        var enabled = false
    }

    struct Change: Codable {
        let item: InventoryItem
        let source: String

        init(_ item: InventoryItem) throws {
            // Archive order, label history and code origin stay on the devices and in iCloud.
            var item = item
            item.archiveRevision = nil
            item.label = nil
            item.codeOrigin = nil
            self.item = item
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            source = Data(SHA256.hash(data: try encoder.encode(item))).base64EncodedString()
        }
    }

    struct Batch: Encodable {
        let device: UUID
        var changes = [Change]()
        var removed = [String]()
    }

    struct Reply: Decodable {
        struct Edit: Decodable {
            struct Fields: Decodable {
                let name: String?
                let stockAmount: Int?
                let status: String?
            }
            let id: UUID
            let source: String
            let fields: Fields
        }
        let edits: [Edit]
        let conflicts: [String]
    }

    @Published private(set) var state = State()
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    var editors = Set<UUID>()
    private let store: InventoryStore
    private let file: URL
    private var timer: Task<Void, Never>?
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    init(store: InventoryStore) {
        self.store = store
        file = store.folder.appendingPathComponent("ServerSync.json")
        if FileManager.default.fileExists(atPath: file.path) {
            do { state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
            catch { message = "Could not load server sync settings." }
        }
    }

    private var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.Foundation.Inventory.server",
         kSecAttrAccount as String: state.device.uuidString]
    }

    private func save(_ next: State) throws {
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        state = next
    }

    func connect(_ address: String, token: String, cloud: CloudSync) {
        guard !busy else { return }
        guard let url = URL(string: address), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              token.count >= 32 else { message = "Enter an HTTPS server URL and device key."; return }
        var next = state
        if next.route != cloud.serverRoute && !next.endpoint.isEmpty {
            next.device = UUID()
        }
        if next.endpoint != address || next.route != cloud.serverRoute {
            next.hashes = [:]
        }
        next.endpoint = address
        next.route = cloud.serverRoute
        next.enabled = true
        var entry = key
        entry[kSecAttrAccount as String] = next.device.uuidString
        SecItemDelete(entry as CFDictionary)
        entry[kSecValueData as String] = Data(token.utf8)
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else {
            message = "Could not save device key in Keychain."
            return
        }
        do { try save(next); activate(cloud) }
        catch { message = error.localizedDescription }
    }

    func disconnect() {
        guard !busy else { return }
        var next = state
        next.enabled = false
        do {
            try save(next)
            timer?.cancel()
            SecItemDelete(key as CFDictionary)
            message = "Disconnected. The server keeps its copy."
        } catch { message = error.localizedDescription }
    }

    func activate(_ cloud: CloudSync) {
        timer?.cancel()
        guard state.enabled else { return }
        sync(cloud)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                self?.sync(cloud)
            }
        }
    }

    func sync(_ cloud: CloudSync) {
        guard state.enabled, !busy, editors.isEmpty else { return }
        guard state.route == cloud.serverRoute, store.loadedSafely else {
            message = "Paused. Check the local inventory and iCloud account."
            return
        }
        busy = true
        Task {
            do {
                var query = key
                query[kSecReturnData as String] = true
                var data: CFTypeRef?
                guard SecItemCopyMatching(query as CFDictionary, &data) == errSecSuccess,
                      let bytes = data as? Data, let token = String(data: bytes, encoding: .utf8),
                      let url = URL(string: state.endpoint), url.scheme == "https" else {
                    throw SharingProblem("Reconnect with the device key.")
                }
                let (batch, next) = try snapshot()
                var request = URLRequest(url: url.appendingPathComponent("sync"), timeoutInterval: 20)
                request.httpMethod = "POST"
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(batch)
                // An interrupted response can mean the server already committed the request.
                // Mark touched IDs uncertain so even a subsequent local deletion is sent.
                if !batch.changes.isEmpty || !batch.removed.isEmpty {
                    var pending = state
                    for change in batch.changes { pending.hashes[change.item.id.uuidString] = "" }
                    for id in batch.removed { pending.hashes[id] = "" }
                    try save(pending)
                }
                let (body, response) = try await session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else { throw SharingProblem("Server sync failed (HTTP \(code)).") }
                guard state.route == cloud.serverRoute else { throw SharingProblem("Inventory account changed.") }
                let reply = try JSONDecoder().decode(Reply.self, from: body)
                if next.hashes != state.hashes { try save(next) }
                guard editors.isEmpty else { throw SharingProblem("Waiting for the editor to close.") }
                try apply(reply)
                message = reply.conflicts.isEmpty ? "Synced at " + Date().formatted(date: .omitted, time: .standard)
                    : "Kept device changes for \(reply.conflicts.count) conflicting items."
            } catch { message = error.localizedDescription }
            busy = false
        }
    }

    func snapshot() throws -> (Batch, State) {
        var next = state
        next.hashes = [:]
        var batch = Batch(device: state.device)
        // Archived items leave the mirror through `removed` and return in full
        // when restored, so no server version can list or edit them meanwhile.
        for item in store.activeItems where !Taxonomy.isTest(item.classification) {
            let change = try Change(item)
            let id = item.id.uuidString
            next.hashes[id] = change.source
            if state.hashes[id] != change.source { batch.changes.append(change) }
        }
        batch.removed = state.hashes.keys.filter { next.hashes[$0] == nil }
        return (batch, next)
    }

    func apply(_ reply: Reply) throws {
        for edit in reply.edits {
            guard var item = store.activeItems.first(where: { $0.id == edit.id }),
                  !Taxonomy.isTest(item.classification), try Change(item).source == edit.source else { continue }
            let original = item
            if let name = edit.fields.name {
                guard !name.isEmpty, name.count <= 256 else { throw SharingProblem("Invalid name from server.") }
                item.name = name
            }
            let action = try original.agentStockAction(amount: edit.fields.stockAmount, status: edit.fields.status)
            if let action = action { _ = try original.applyingStock(action) }
            if (item != original || action != nil) && !store.upsert(item, replacing: original, stock: action) {
                throw SharingProblem(store.storageError ?? "Could not save server change.")
            }
        }
    }
}

struct ServerSettings: View {
    @EnvironmentObject var agents: AgentAccess
    @EnvironmentObject var cloud: CloudSync
    @State private var endpoint = ""
    @State private var token = ""

    var body: some View {
        Section("Inventory server") {
            if agents.state.enabled {
                Text(agents.state.endpoint)
                Button("Sync with Server") { agents.sync(cloud) }
                Button("Disconnect Server") { agents.disconnect() }
            } else {
                Text("Connect one device per collection. This sends item details and codes without photos, archived items or test items. Server edits sync back to this device and iCloud.")
                    .font(.footnote).foregroundColor(.secondary)
                TextField("HTTPS server URL", text: $endpoint)
                    .onAppear { endpoint = agents.state.endpoint }
                SecureField("Device key", text: $token)
                Button("Connect and Sync") {
                    agents.connect(endpoint, token: token, cloud: cloud)
                    token = ""
                }
            }
            Text("The server receives a stock revision to protect Missing items during offline edits. Agents see the stock amount and status without the revision.")
                .font(.footnote).foregroundColor(.secondary)
            if agents.busy { ProgressView() }
            if !agents.message.isEmpty { Text(agents.message).font(.footnote) }
        }
        .disabled(agents.busy)
    }
}
