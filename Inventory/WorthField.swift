import SwiftUI

extension Money {
    /// UserDefaults key. Empty follows the device's region.
    static let preferenceKey = "preferredCurrency"
    static var saved: String { preferred(UserDefaults.standard.string(forKey: preferenceKey) ?? "") }
}

/// One unit's worth: an amount in a currency, Unknown or N/A. Used by New Item
/// Setup and the full editor. Nothing is saved until the item is.
struct WorthField: View {
    @Binding var input: WorthInput
    @FocusState private var focused: Bool
    @State private var choosing = false

    private var problem: String? {
        do { _ = try WorthInput.parse(input.text, currency: input.currency); return nil }
        catch { return error.localizedDescription }
    }
    /// How the typed amount will be read, so punctuation can't surprise anyone.
    private var reading: String? {
        (try? WorthInput.parse(input.text, currency: input.currency)).flatMap { $0 }
            .map { Money.text($0, currency: input.currency) + " each" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Worth", selection: $input.mode) {
                ForEach(WorthInput.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
            switch input.mode {
            case .amount: amount
            case .unknown:
                note("Saved as unknown and left out of totals. Price lookup isn't available yet.")
            case .notApplicable:
                note("Left out of totals and never looked up.")
            }
        }
        .sheet(isPresented: $choosing) {
            CurrencyPicker(selected: input.currency) { input.currency = $0 }
        }
    }

    @ViewBuilder private var amount: some View {
        HStack(spacing: 10) {
            TextField(Money.text(0, currency: nil), text: $input.text)
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityLabel("Worth per unit")
                .inventoryFieldBox()
                #if os(iOS)
                .keyboardType(.decimalPad)
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        if focused {
                            Spacer()
                            Button("Done") { focused = false }
                        }
                    }
                }
                #endif
            Button { choosing = true } label: {
                HStack(spacing: 4) {
                    Text(input.currency ?? "Currency")
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                }
                .frame(height: 24)
            }
            .buttonStyle(.bordered)
            .fixedSize()
            .accessibilityLabel("Currency, \(input.currency.map { Money.name($0) } ?? "not set")")
        }
        if let problem = problem {
            Text(problem).font(.callout).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
        } else if let reading = reading {
            Text(reading).font(.callout).foregroundColor(.placeholderBlue)
        }
        if input.currency == nil {
            note("This amount was saved without a currency. Choose one if you know it. The number won't change.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Every ISO currency, searchable by code or name.
struct CurrencyPicker: View {
    @Environment(\.dismiss) private var dismiss
    let selected: String?
    let onSelect: (String) -> Void
    @State private var search = ""

    var body: some View {
        let results = Money.search(search, preferred: Money.saved)
        VStack(spacing: 0) {
            HStack {
                Text("Currency").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            TextField("Search by name or code", text: $search)
                .textFieldStyle(.plain)
                .inventoryFieldBox()
                .padding(.horizontal)
                .padding(.bottom, 10)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(results, id: \.self) { code in
                        Button {
                            onSelect(code)
                            dismiss()
                        } label: {
                            HStack {
                                Text(code).font(.system(size: 15, design: .monospaced)).frame(width: 52, alignment: .leading)
                                Text(Money.name(code)).lineLimit(1)
                                Spacer()
                                if code == selected { Image(systemName: "checkmark").foregroundColor(.accentColor) }
                            }
                            .padding(.horizontal)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(code == selected ? .isSelected : [])
                    }
                    if results.isEmpty { Text("No currency matches.").foregroundColor(.secondary).padding(30) }
                }
            }
        }
        #if os(macOS)
        .frame(width: 380, height: 480)
        #endif
        .background(Color.appBackground.ignoresSafeArea())
    }
}

/// Totals by currency, the preferred currency, and older amounts without one.
struct WorthSummaryView: View {
    @EnvironmentObject private var store: InventoryStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Money.preferenceKey) private var saved = ""
    private enum Choosing: Identifiable { case preferred, older; var id: Self { self } }
    @State private var choosing: Choosing?
    @State private var assigning: String?

    private var preferred: String { Money.preferred(saved) }

    var body: some View {
        let summary = WorthSummary(store.items, preferred: preferred)
        VStack(spacing: 0) {
            HStack {
                Text("Value").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if summary.groups.isEmpty { Text("No item has a worth yet.").foregroundColor(.secondary) }
                    ForEach(summary.groups) { card($0) }
                    if summary.groups.count > 1 {
                        Text("Currencies are totaled separately. Nothing is converted.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    Text(others(summary)).font(.footnote).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Preferred currency")
                            Text("Used for new items on this device. Saved items keep theirs.")
                                .font(.footnote).foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(preferred) { choosing = .preferred }.buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 540)
        #endif
        .background(Color.appBackground.ignoresSafeArea())
        .sheet(item: $choosing) { which in
            CurrencyPicker(selected: which == .preferred ? preferred : nil) { code in
                if which == .preferred { saved = code }
                // Let the picker close before the confirmation opens.
                else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { assigning = code } }
            }
        }
        .confirmationDialog("Record older amounts as \(assigning ?? "")?",
                            isPresented: Binding(get: { assigning != nil }, set: { if !$0 { assigning = nil } }),
                            titleVisibility: .visible, presenting: assigning) { code in
            Button("Use \(code)") { store.assignCurrency(code) }
            Button("Cancel", role: .cancel) {}
        } message: { code in
            Text("Every active item with an amount and no currency will be marked \(code). The numbers stay the same and nothing is converted.")
        }
    }

    private func card(_ group: WorthSummary.Group) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(group.currency.map { "\($0) · \(Money.name($0))" } ?? "No currency recorded")
                .font(.system(size: 13, weight: .semibold)).foregroundColor(.white.opacity(0.7))
            if group.uncounted < group.items {
                Text(Money.text(group.stock, currency: group.currency)).font(.system(size: 26, weight: .bold))
                Text("Stock on hand · stock amount × worth per unit")
                    .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if group.missing > 0 { line("Missing", Money.text(group.missing, currency: group.currency)) }
            line("One of each item", Money.text(group.units, currency: group.currency))
            if group.uncounted > 0 {
                Text("\(group.uncounted) item\(group.uncounted == 1 ? " has" : "s have") no stock amount, so \(group.uncounted == 1 ? "it counts" : "they count") only under One of each item.")
                    .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if group.currency == nil {
                Button("Set a Currency…") { choosing = .older }.buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .inventoryFieldBox()
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
        .font(.system(size: 14))
    }

    private func others(_ summary: WorthSummary) -> String {
        "Not included: \(summary.unknown) unknown, \(summary.notApplicable) N/A, \(summary.blank) with no worth entered, and archived items."
    }
}
