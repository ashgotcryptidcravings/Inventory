import SwiftUI

extension Color {
    static let appBackground = Color(red: 0.07, green: 0.07, blue: 0.08)
    static let panelBackground = Color(red: 0.12, green: 0.12, blue: 0.13)
    static let placeholderBlue = Color(red: 0.27, green: 0.75, blue: 0.93)
    /// Filled field and card background, like the system's dark grouped cells.
    static let fieldBackground = Color(red: 0.17, green: 0.17, blue: 0.18)
}

/// Display only. Never store or sync the placeholder as an item's photo.
struct ItemPhoto: View {
    let image: PlatformImage?
    private static let fallback = Bundle.main.url(forResource: "NoImage", withExtension: "jpg")
        .flatMap { PlatformImage.load(contentsOf: $0) }

    var body: some View {
        if let image = image {
            Image(platformImage: image).resizable().scaledToFill()
        } else if let fallback = Self.fallback {
            Image(platformImage: fallback).resizable().scaledToFill()
                .accessibilityLabel("No item photo")
        } else {
            Color.placeholderBlue
        }
    }
}

extension View {
    /// A filled, borderless field in the style of the system's grouped cells.
    func inventoryFieldBox() -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.fieldBackground)
            )
    }
}

extension View {
    /// Greys out and disables a New Item Setup page while the Test preset holds it.
    func presetLocked(_ locked: Bool) -> some View {
        disabled(locked).opacity(locked ? 0.55 : 1)
    }
}

/// Fields grouped into one rounded card with hairline dividers, like Contacts.
struct FieldGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) { content() }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.fieldBackground)
            )
    }
}

/// One labeled row inside a FieldGroup.
struct FieldRow<Content: View>: View {
    let label: String
    var divider = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(label)
                    .foregroundColor(.white.opacity(0.6))
                    .frame(width: 92, alignment: .leading)
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            if divider {
                Rectangle().fill(Color.white.opacity(0.1)).frame(height: 0.5).padding(.leading, 14)
            }
        }
    }
}
