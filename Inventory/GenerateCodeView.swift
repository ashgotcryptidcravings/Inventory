import SwiftUI

/// Makes an identifier from brand and name for an item without its own code.
/// Nothing changes until Use This Code, and the item still has to be saved.
struct GenerateCodeView: View {
    @EnvironmentObject private var store: InventoryStore
    @Environment(\.dismiss) private var dismiss
    let itemID: UUID
    /// A new item can be dropped in favor of one that already exists.
    let isNew: Bool
    let onUse: (GeneratedCode) -> Void
    let onOpen: (UUID) -> Void
    @State private var brand: String
    @State private var name: String
    @State private var copy = 1
    @State private var copiedReport = false

    init(item: InventoryItem, isNew: Bool, onUse: @escaping (GeneratedCode) -> Void, onOpen: @escaping (UUID) -> Void) {
        itemID = item.id
        self.isNew = isNew
        self.onUse = onUse
        self.onOpen = onOpen
        _brand = State(initialValue: item.manufacturer)
        _name = State(initialValue: item.name)
    }

    private var result: Result<GeneratedCode, Error> { Result { try GeneratedCode.make(brand: brand, name: name, copy: copy) } }
    private func conflict(_ code: String) -> InventoryItem? { store.item(withBarcode: code, excluding: itemID) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Generate Identifier").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    FieldGroup {
                        FieldRow(label: "Brand") { TextField("Optional", text: $brand).textFieldStyle(.plain) }
                        FieldRow(label: "Name", divider: false) { TextField("Required", text: $name).textFieldStyle(.plain) }
                    }
                    .onChange(of: brand) { _ in copy = 1 }
                    .onChange(of: name) { _ in copy = 1 }
                    Text("Only used to make the identifier. Renaming the item later won't change its code.")
                        .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    switch result {
                    case .success(let made): preview(made)
                    case .failure(let error): failure(error)
                    }
                }
                .padding(20)
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 620)
        #endif
        .background(Color.appBackground.ignoresSafeArea())
    }

    @ViewBuilder private func preview(_ made: GeneratedCode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Reads back as").font(.footnote).foregroundColor(.secondary)
            Text([made.brand, made.name].filter { !$0.isEmpty }.joined(separator: " · ") + (made.copy > 1 ? " · copy \(made.copy)" : ""))
                .font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
        }
        CodeView(code: made.code, kind: .qr, maxWidth: 220, max2D: 170)
        if let other = conflict(made.code) {
            conflictView(other, made)
        } else {
            Button { onUse(made); dismiss() } label: {
                Text("Use This Code").frame(maxWidth: .infinity).padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func conflictView(_ other: InventoryItem, _ made: GeneratedCode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(other.isArchived ? "\(other.displayName) in the Archive already has this identifier."
                                   : "\(other.displayName) already has this identifier.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            if isNew {
                Text("If this is the same thing, \(other.isArchived ? "restore" : "open") it. This new item is then discarded. If it's a separate one, give it its own identifier.")
                    .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(other.isArchived ? "Restore Existing Item" : "Open Existing Item") {
                    if other.isArchived && !store.unarchive(other.id) { return }
                    dismiss()
                    onOpen(other.id)
                }
                .buttonStyle(.bordered)
            }
            Button("Make a Separate Identifier") { copy = nextCopy() }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inventoryFieldBox()
    }

    /// The first copy number no saved item uses, archived ones included.
    private func nextCopy() -> Int {
        (2...9999).first { number in
            guard let made = try? GeneratedCode.make(brand: brand, name: name, copy: number) else { return true }
            return conflict(made.code) == nil
        } ?? 9999
    }

    @ViewBuilder private func failure(_ error: Error) -> some View {
        if case .empty = error as? GeneratedCode.Problem {
            Text(error.localizedDescription).foregroundColor(.secondary)
        } else {
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if case .mismatch(let report) = error as? GeneratedCode.Problem {
            Text("The report has lengths and character types only, not the brand or name.")
                .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(copiedReport ? "Copied" : "Copy Report") {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report, forType: .string)
                #else
                UIPasteboard.general.string = report
                #endif
                copiedReport = true
            }
            .buttonStyle(.bordered)
        }
    }
}
