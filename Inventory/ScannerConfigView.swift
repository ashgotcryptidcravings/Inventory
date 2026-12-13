import SwiftUI

/// One programming barcode from the RS5100 Product Reference Guide.
/// The images are cut straight from the guide (see ScannerConfig/), so they
/// encode exactly what Zebra printed, including any control characters.
struct ConfigBarcode: Codable, Identifiable, Hashable {
    let id: String
    let chapter: String
    /// Grouping for the menu, e.g. "Connectivity" › "Pairing & Reconnecting".
    let category: String
    let subcategory: String
    let setting: String
    let parameter: String?
    let label: String
    let isDefault: Bool
    let page: Int
    let file: String
}

struct ConfigSetting: Identifiable, Hashable {
    let chapter: String
    let category: String
    let subcategory: String
    let name: String
    let parameter: String?
    /// What the setting does, from the Product Reference Guide.
    let description: String
    let barcodes: [ConfigBarcode]
    var id: String { chapter + "›" + name }
    var path: String { category + " › " + subcategory }
}

struct ConfigSubcategory: Identifiable {
    let name: String
    let settings: [ConfigSetting]
    let id: String
}

struct ConfigCategory: Identifiable {
    let name: String
    let icon: String
    let subcategories: [ConfigSubcategory]
    var id: String { name }
}

final class ConfigBarcodeLibrary {
    static let shared = ConfigBarcodeLibrary()

    let categories: [ConfigCategory]
    let allSettings: [ConfigSetting]
    let quickAccess: [ConfigSetting]
    private let folder: URL?

    /// Settings most people need first.
    private static let quickNames = [
        "Bluetooth Host Type (connection mode)", "Host Trigger Event Mode", "Default Parameters", "Unpairing",
        "Auto-reconnect", "Beeper Volume", "Beep After Good Decode", "Add an Enter Key", "Batch Mode",
    ]

    /// Menu order of the categories, with their icons.
    private static let categoryOrder: [(String, String)] = [
        ("Connectivity", "antenna.radiowaves.left.and.right"),
        ("Beeper & Feedback", "speaker.wave.2"),
        ("Scanning", "barcode.viewfinder"),
        ("Data & Output", "text.append"),
        ("Barcode Types", "barcode"),
        ("System & Power", "gearshape"),
        ("Value Entry & Testing", "number"),
    ]

    private init() {
        folder = Bundle.main.url(forResource: "ScannerConfig", withExtension: nil)
        let barcodes: [ConfigBarcode] = folder
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent("barcodes.json")) }
            .flatMap { try? JSONDecoder().decode([ConfigBarcode].self, from: $0) } ?? []
        // Keyed "chapter›setting".
        let descriptions: [String: String] = folder
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent("descriptions.json")) }
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]

        // Settings in the guide's order (each setting's barcodes are consecutive).
        var settings: [ConfigSetting] = []
        var current: [ConfigBarcode] = []
        func flush() {
            guard let first = current.first else { return }
            let name = first.setting.trimmingCharacters(in: CharacterSet(charactersIn: " *"))
            let description = descriptions[first.chapter + "›" + first.setting]
                ?? descriptions[first.chapter + "›" + name] ?? ""
            settings.append(ConfigSetting(chapter: first.chapter, category: first.category,
                                          subcategory: first.subcategory, name: name,
                                          parameter: first.parameter, description: description,
                                          barcodes: current))
            current = []
        }
        for barcode in barcodes {
            if let last = current.last, last.chapter != barcode.chapter || last.setting != barcode.setting {
                flush()
            }
            current.append(barcode)
        }
        flush()
        allSettings = settings

        // Category › subcategory › setting. Subcategories keep the order they first
        // appear in the guide; settings inside them keep the guide's order.
        let known = Self.categoryOrder.map(\.0)
        let extra = settings.map(\.category).filter { !known.contains($0) }
        let order = Self.categoryOrder + Array(Set(extra)).sorted().map { ($0, "folder") }
        categories = order.compactMap { name, icon in
            let inCategory = settings.filter { $0.category == name }
            guard !inCategory.isEmpty else { return nil }
            var subNames: [String] = []
            for s in inCategory where !subNames.contains(s.subcategory) { subNames.append(s.subcategory) }
            let subs = subNames.map { sub in
                ConfigSubcategory(name: sub, settings: inCategory.filter { $0.subcategory == sub },
                                  id: name + "›" + sub)
            }
            return ConfigCategory(name: name, icon: icon, subcategories: subs)
        }
        quickAccess = Self.quickNames.compactMap { name in settings.first { $0.name == name } }
    }

    func image(for barcode: ConfigBarcode) -> PlatformImage? {
        folder.flatMap { PlatformImage.load(contentsOf: $0.appendingPathComponent(barcode.file)) }
    }
}

struct ScannerConfigView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selection: ConfigSetting?
    /// Subcategories open in the sidebar.
    @State private var expanded: Set<String> = []

    private let library = ConfigBarcodeLibrary.shared

    var body: some View {
        #if os(macOS)
        macBody
        #else
        NavigationStack {
            List {
                if search.isEmpty {
                    Section("Common") {
                        ForEach(library.quickAccess) { link($0) }
                    }
                    ForEach(library.categories) { category in
                        Section {
                            ForEach(category.subcategories) { sub in
                                DisclosureGroup {
                                    ForEach(sub.settings) { link($0) }
                                } label: {
                                    HStack {
                                        Text(sub.name)
                                        Spacer()
                                        Text("\(sub.settings.count)").font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }
                        } header: {
                            Label(category.name, systemImage: category.icon)
                        }
                    }
                } else {
                    Section("Results") {
                        ForEach(searchResults) { link($0, showPath: true) }
                    }
                }
            }
            .searchable(text: $search, prompt: "Search settings")
            .navigationTitle("Configuration Barcodes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #endif
    }

    #if os(iOS)
    private func link(_ setting: ConfigSetting, showPath: Bool = false) -> some View {
        NavigationLink {
            ConfigSettingDetail(setting: setting, library: library)
                .navigationTitle(setting.name)
                .navigationBarTitleDisplayMode(.inline)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(setting.name).lineLimit(2)
                if showPath { Text(setting.path).font(.caption).foregroundColor(.secondary) }
            }
        }
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Scanner Configuration Barcodes")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                TextField("Search settings…", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()

            HStack(spacing: 0) {
                sidebar
                    .frame(width: 300)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 980, height: ScannerPairingView.sheetHeight)
        .onAppear { selection = selection ?? library.quickAccess.first }
        .onChange(of: selection) { setting in
            // Reveal the selection's subcategory (e.g. when picked from Common or search).
            if let setting = setting { expanded.insert(setting.category + "›" + setting.subcategory) }
        }
    }
    #endif

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            if search.isEmpty {
                Section("Common") {
                    ForEach(library.quickAccess) { row($0) }
                }
                ForEach(library.categories) { category in
                    Section {
                        ForEach(category.subcategories) { sub in
                            DisclosureGroup(isExpanded: binding(for: sub.id)) {
                                ForEach(sub.settings) { row($0) }
                            } label: {
                                HStack {
                                    Text(sub.name)
                                    Spacer()
                                    Text("\(sub.settings.count)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    } header: {
                        Label(category.name, systemImage: category.icon)
                    }
                }
            } else {
                Section("Results") {
                    ForEach(searchResults) { row($0, showPath: true) }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) },
                set: { open in if open { expanded.insert(id) } else { expanded.remove(id) } })
    }

    private func row(_ setting: ConfigSetting, showPath: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(setting.name).lineLimit(2)
            if showPath {
                Text(setting.path).font(.caption).foregroundColor(.secondary)
            }
        }
        .tag(setting)
    }

    private var searchResults: [ConfigSetting] {
        let terms = search.lowercased().split(separator: " ").map(String.init)
        return library.allSettings.filter { setting in
            let haystack = ([setting.name, setting.category, setting.subcategory, setting.chapter,
                             setting.parameter ?? "", setting.description]
                            + setting.barcodes.map(\.label)).joined(separator: " ").lowercased()
            return terms.allSatisfy(haystack.contains)
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let setting = selection {
            ConfigSettingDetail(setting: setting, library: library)
                .id(setting.id)
        } else {
            Text("Choose a setting")
                .foregroundColor(.secondary)
        }
    }
}

/// One setting: its description and barcodes, ready to scan off the screen.
struct ConfigSettingDetail: View {
    let setting: ConfigSetting
    let library: ConfigBarcodeLibrary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(setting.name).font(.system(size: 22, weight: .semibold))
                    Text([setting.path, setting.parameter].compactMap { $0 }.joined(separator: " · "))
                        .foregroundColor(.secondary)
                    if !setting.description.isEmpty {
                        Text(setting.description)
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(.top, 6)
                    }
                    Text("Point the scanner at the screen and scan one barcode. ★ marks the factory default.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.top, 4)
                }
                ForEach(setting.barcodes) { barcode in
                    BarcodeCard(barcode: barcode, image: library.image(for: barcode))
                }
            }
            .padding(Platform.isMac ? 24 : 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct BarcodeCard: View {
    let barcode: ConfigBarcode
    let image: PlatformImage?

    /// Crops are 8 px per printed point; show them 1.5× their printed size.
    private var displaySize: CGSize {
        guard let cg = image?.cgImageValue else { return .zero }
        let scale: CGFloat = 1.5 / 8
        var size = CGSize(width: CGFloat(cg.width) * scale, height: CGFloat(cg.height) * scale)
        if size.width > 560 {   // a few wide symbols: keep them on screen
            size = CGSize(width: 560, height: size.height * 560 / size.width)
        }
        return size
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if barcode.isDefault {
                    Image(systemName: "star.fill").foregroundColor(.yellow)
                }
                Text(barcode.label).font(.system(size: 15, weight: .medium))
                Spacer()
                Text("Guide p. \(barcode.page)").font(.caption).foregroundColor(.secondary)
            }
            if let image = image {
                Image(platformImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: displaySize.width, maxHeight: displaySize.height)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 16)
                    .background(Color.white)
                    .cornerRadius(8)
            } else {
                Text("Image missing").foregroundColor(.red)
            }
        }
    }
}
