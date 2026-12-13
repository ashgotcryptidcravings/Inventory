import SwiftUI

extension Color {
    static let appBackground = Color(red: 0.07, green: 0.07, blue: 0.08)
    static let panelBackground = Color(red: 0.12, green: 0.12, blue: 0.13)
    static let placeholderBlue = Color(red: 0.27, green: 0.75, blue: 0.93)
}

extension View {
    /// Dark rounded box with a light outline, like the fields in the mockup.
    func inventoryFieldBox() -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.35), lineWidth: 2)
            )
    }
}
