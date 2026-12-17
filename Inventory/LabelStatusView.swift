import SwiftUI

extension InventoryItem {
    var labelTint: Color {
        if labelNeedsAttention { return .orange }
        switch labelCondition {
        case .verified: return .green
        case .printed: return .blue
        default: return .gray
        }
    }
    var labelSymbol: String { labelNeedsAttention ? "exclamationmark.triangle" : "tag" }
}

/// The label filter in the item list.
enum LabelFilter: String, CaseIterable, Identifiable {
    case any = "Any Label", attention = "Needs Attention", unprinted = "Unprinted"
    case awaiting = "Awaiting Verification", verified = "Verified", unlabeled = "Unlabeled"
    case damaged = "Damaged", unverified = "Unverified"
    var id: Self { self }

    func includes(_ item: InventoryItem) -> Bool {
        if self == .any { return true }
        guard item.hasCode, !Taxonomy.isTest(item.classification) else { return false }
        switch self {
        case .any: return true
        case .attention: return item.labelNeedsAttention
        case .unprinted: return item.labelCondition == .unprinted
        case .awaiting: return item.labelCondition == .printed
        case .verified: return item.labelCondition == .verified
        case .unlabeled: return item.labelCondition == .unlabeled
        case .damaged: return item.labelCondition == .damaged
        case .unverified: return item.labelCondition == nil
        }
    }
}

/// One item's label: print it, confirm it is on the right object and scan it,
/// or report a problem. Also the Print Now or Later step after New Item Setup.
struct LabelStatusView: View {
    @EnvironmentObject private var store: InventoryStore
    @EnvironmentObject private var center: PrintCenter
    @EnvironmentObject private var scanner: ScannerManager
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    /// Opened right after the item was added.
    var justAdded = false

    private enum Nested: Identifiable {
        case print(InventoryItem), camera
        var id: String { if case .camera = self { return "camera" } else { return "print" } }
    }
    @State private var nested: Nested?
    @State private var placed = false
    /// The item as it was when the placement was confirmed.
    @State private var expected: InventoryItem?
    @State private var result: (text: String, good: Bool)?
    @State private var reporting = false

    private var item: InventoryItem? { store.activeItems.first { $0.id == id } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(justAdded ? "Item Added" : "Label").font(.headline)
                Spacer()
                Button(justAdded && item?.labelCondition == .unprinted ? "Later" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                if let item = item {
                    content(item).padding(20)
                } else {
                    Text(LabelProblem.stale.rawValue).foregroundColor(.orange).padding(40)
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 600)
        #else
        // Keyboard-mode scanners type; catch that while a scan is expected.
        .background(KeyboardScanCatcher(isActive: placed && nested == nil && !reporting) { scanner.emit($0) })
        #endif
        .background(Color.appBackground.ignoresSafeArea())
        .onReceive(scanner.scans) { scan in if nested == nil { check(scan.value) } }
        .sheet(item: $nested) { which in
            switch which {
            case .print(let item): LabelSheet(item: item)
            case .camera: CameraScanView { check($0.value) }
            }
        }
        .confirmationDialog("What happened to the label?", isPresented: $reporting, titleVisibility: .visible) {
            // Let the dialog close before another sheet opens.
            Button("Print Replacement") { DispatchQueue.main.async { openPrint() } }
            Button("Mark Unlabeled", role: .destructive) { update(.unlabeled) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Print a replacement if it fell off, won't stick, was found loose or can't be read. Mark the item Unlabeled if you can't replace the label now.")
        }
    }

    private func content(_ item: InventoryItem) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ItemPhoto(image: store.image(for: item))
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.displayName).font(.title3.weight(.semibold)).lineLimit(2)
                    Text(item.barcode ?? "").font(.system(size: 13, design: .monospaced))
                        .foregroundColor(.secondary).lineLimit(2)
                    LabelBadge(item: item)
                }
            }
            if item.labelWarning {
                Label("Unlabeled. Print and attach a replacement so this item isn't misplaced, damaged or lost. This clears once the new label is verified.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text(explanation(item)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = center.error { Text(problem).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true) }
            let queued = center.jobs.queue.filter { $0.item.id == id }.count
            if queued > 0 {
                Text("\(queued) label\(queued == 1 ? "" : "s") waiting in Print on this device.").font(.callout).foregroundColor(.secondary)
            }
            if item.labelCondition == .printed {
                verification(item)
                printButton(item)
            } else {
                printButton(item)
                verification(item)
            }
            if item.labelCondition != .unprinted { problems(item) }
            history(item)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func explanation(_ item: InventoryItem) -> String {
        switch item.labelCondition {
        case .unprinted:
            return justAdded ? "Print a label now, or choose Later. If the item already carries this code, you can scan that instead."
                : "No label has been printed for this item yet."
        case .printed: return "Stick the label on the item, then scan it to confirm it reads correctly."
        case .verified: return "The label was scanned on this item and reads correctly."
        case .unlabeled: return "This item has no label attached."
        case .damaged: return "The label is damaged. Print a replacement, then scan it."
        case nil:
            return item.label?.events.isEmpty == false
                ? "The item's code changed after its last label. Print a new one, or scan the label that's on it now."
                : "There's no record of a label being checked. Scan the one on the item, or print a new one."
        }
    }

    @ViewBuilder private func printButton(_ item: InventoryItem) -> some View {
        let first = item.label?.events.isEmpty ?? true   // nothing to replace, as far as we know
        let title = first ? (justAdded ? "Print Now" : "Print Label") : "Print Replacement"
        let button = Button(action: openPrint) {
            Label(title, systemImage: "printer").frame(maxWidth: .infinity).padding(.vertical, 3)
        }
        if item.labelCondition == .printed || item.labelCondition == .verified {
            button.buttonStyle(.bordered)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    private func verification(_ item: InventoryItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.labelCondition == .verified ? "Check Again" : "Verify").font(.headline)
            Toggle("The label is on this item", isOn: Binding(get: { placed }, set: { on in
                placed = on
                expected = on ? item : nil
                result = nil
            }))
            .toggleStyle(.switch)
            if placed {
                Button { nested = .camera } label: { Label("Scan with Camera", systemImage: "camera.viewfinder") }
                    .buttonStyle(.bordered)
                Text("Or scan it now with your ring scanner.").font(.footnote).foregroundColor(.secondary)
            }
            if let result = result {
                Label(result.text, systemImage: result.good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(result.good ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inventoryFieldBox()
    }

    private func problems(_ item: InventoryItem) -> some View {
        HStack(spacing: 10) {
            if item.labelCondition != .unlabeled {
                Button("Report a Problem…") { reporting = true }
                if item.labelCondition != .damaged { Button("Mark Damaged") { update(.damaged) } }
            }
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private func history(_ item: InventoryItem) -> some View {
        if let label = item.label, !label.events.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(label.replacements == 0 ? "History" : "History · \(label.replacements) replacement\(label.replacements == 1 ? "" : "s")")
                    .font(.headline)
                ForEach(Array(label.events.suffix(8).reversed()), id: \.self) { event in
                    HStack {
                        Text(Self.title(event.action))
                        Spacer()
                        Text(event.date.formatted(date: .abbreviated, time: .shortened)).foregroundColor(.secondary)
                    }
                    .font(.system(size: 13))
                }
            }
        }
    }

    private static func title(_ action: String) -> String {
        switch action {
        case "printed": return "Printed"
        case "systemPrinted": return "Sent to system printer"
        case "verified": return "Verified by scan"
        case "unlabeled": return "Marked unlabeled"
        case "damaged": return "Marked damaged"
        default: return "Updated"
        }
    }

    // MARK: Actions

    private func openPrint() {
        guard let item = item else { return }
        placed = false
        expected = nil
        result = nil
        nested = .print(item)
    }

    private func update(_ action: LabelAction) {
        placed = false
        expected = nil
        result = nil
        do { try store.updateLabel(action, for: id) }
        catch { result = (error.localizedDescription, false) }
    }

    /// Every scan lands here while the sheet is open. Only a match counts, and
    /// the confirmation is used up so a second callback can't verify twice.
    private func check(_ code: String) {
        guard placed, let expected = expected else {
            result = (LabelProblem.placement.rawValue, false)
            return
        }
        do {
            // A camera label holds the item's address instead of its code.
            let code = ItemLink.id(in: code) == expected.id ? expected.barcode ?? "" : code
            try store.verifyLabel(expected, scanned: code, placed: true)
            placed = false
            self.expected = nil
            result = ("Verified. This label reads correctly.", true)
            Platform.successFeedback()
        } catch {
            result = (error.localizedDescription, false)
            if error as? LabelProblem == .stale { placed = false; self.expected = nil }
            scanner.signalError()
        }
    }
}

/// The label's condition in words, with color as a second cue.
struct LabelBadge: View {
    let item: InventoryItem
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: item.labelSymbol)
            Text(item.labelConditionName.uppercased())
        }
        .font(.system(size: 11, weight: .bold))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(item.labelTint.opacity(0.85)))
        .foregroundColor(item.labelTint == .gray || item.labelTint == .blue ? .white : .black)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Label, \(item.labelConditionName)")
    }
}
