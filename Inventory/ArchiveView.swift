import SwiftUI

/// Archived items: search, restore, or permanently delete after a confirmation.
struct ArchiveView: View {
    @EnvironmentObject private var store: InventoryStore
    @EnvironmentObject private var center: PrintCenter
    @Environment(\.dismiss) private var dismiss
    @State private var search: String
    @State private var purging: InventoryItem?

    init(search: String = "") { _search = State(initialValue: search) }

    private var results: [InventoryItem] { store.archivedItems.filter { $0.matches(search) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Archive").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            content
        }
        #if os(macOS)
        .frame(width: 720, height: 560)
        #endif
        .background(Color.appBackground.ignoresSafeArea())
        .confirmationDialog("Permanently delete \u{201C}\(purging?.displayName ?? "")\u{201D}?",
                            isPresented: Binding(get: { purging != nil }, set: { if !$0 { purging = nil } }),
                            titleVisibility: .visible, presenting: purging) { item in
            Button("Delete Permanently", role: .destructive) { withAnimation { _ = store.purge(item.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text(purgeMessage($0)) }
        .alert("Archive", isPresented: Binding(get: { store.storageError != nil },
                                               set: { if !$0 { store.storageError = nil } })) {
            Button("OK") {}
        } message: { Text(store.storageError ?? "") }
    }

    private var content: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                TextField("Search the Archive", text: $search)
                    .textFieldStyle(.plain)
                    .inventoryFieldBox()
                Text("Archived items keep their photo, code, stock and details until you delete them permanently.")
                    .font(.footnote).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if results.isEmpty {
                    Text(store.archivedItems.isEmpty ? "Nothing is archived." : "No archived items match your search.")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
                ForEach(results) { row($0) }
            }
            .padding(16)
        }
    }

    private func row(_ item: InventoryItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ItemRow(item: item, image: store.image(for: item))
            if let other = store.restoreConflict(for: item) {
                Text(ArchiveProblem.codeInUse(other.displayName).localizedDescription)
                    .font(.footnote).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }
            HStack(spacing: 10) {
                if let date = item.archivedAt {
                    Text("Archived \(date.formatted(date: .abbreviated, time: .omitted))")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Spacer()
                Button { withAnimation { _ = store.unarchive(item.id) } } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .disabled(store.restoreConflict(for: item) != nil)
                .accessibilityLabel("Restore \(item.displayName)")
                Button(role: .destructive) { purging = item } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Permanently delete \(item.displayName)")
                    .help("Permanently delete")
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    /// Say exactly what goes, and which private copies stay behind.
    private func purgeMessage(_ item: InventoryItem) -> String {
        var text = "This removes the item\(item.hasImage ? " and its photo" : "") from this device and, if iCloud sync is on, every device using this inventory. You can't undo it."
        let queued = center.jobs.queue.filter { $0.item.id == item.id }.count
        let printed = center.jobs.history.filter { $0.item.id == item.id }.count
        if queued > 0 {
            text += " \(queued) queued label\(queued == 1 ? " stays" : "s stay") in Print but can't print. Remove \(queued == 1 ? "it" : "them") there."
        }
        if printed > 0 { text += " This device's print history keeps \(printed) label\(printed == 1 ? "" : "s") with item details." }
        return text + " Backups you exported are not changed."
    }
}
