#if os(macOS)
// macOS only: this uses AppKit / IOKit / IOBluetooth.
import AppKit
import SwiftUI

/// A click area that shows a photo-source menu: "Choose from Mac…" plus macOS's
/// Continuity Camera items (Take Photo / Scan Documents on a nearby iPhone or iPad).
///
/// Continuity Camera fills in the menu item tagged `importFromDeviceIdentifier`
/// when a responder that accepts images is in the responder chain; this view is
/// that responder and receives the picture in `readSelection(from:)`.
struct PhotoSourceMenu: NSViewRepresentable {
    let onChooseFile: () -> Void
    let onImage: (NSImage) -> Void

    func makeNSView(context: Context) -> PhotoSourceView {
        let view = PhotoSourceView()
        view.onChooseFile = onChooseFile
        view.onImage = onImage
        return view
    }

    func updateNSView(_ view: PhotoSourceView, context: Context) {
        view.onChooseFile = onChooseFile
        view.onImage = onImage
    }
}

final class PhotoSourceView: NSView, NSServicesMenuRequestor {
    var onChooseFile: () -> Void = {}
    var onImage: (NSImage) -> Void = { _ in }

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        // Must be first responder so Continuity Camera offers its items in the menu.
        window?.makeFirstResponder(self)

        let menu = NSMenu()
        let choose = NSMenuItem(title: "Choose from Mac…", action: #selector(chooseFile), keyEquivalent: "")
        choose.target = self
        menu.addItem(choose)
        menu.addItem(.separator())
        // macOS replaces this with "Take Photo", "Scan Documents"… for each nearby device.
        let fromDevice = NSMenuItem(title: "Import from iPhone or iPad", action: nil, keyEquivalent: "")
        fromDevice.identifier = NSMenuItem.importFromDeviceIdentifier
        menu.addItem(fromDevice)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func chooseFile() { onChooseFile() }

    // MARK: NSServicesMenuRequestor

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                  returnType: NSPasteboard.PasteboardType?) -> Any? {
        if let returnType = returnType, sendType == nil,
           NSImage.imageTypes.contains(returnType.rawValue) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func readSelection(from pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.canReadItem(withDataConformingToTypes: NSImage.imageTypes),
              let image = NSImage(pasteboard: pasteboard)
        else { return false }
        onImage(image)
        return true
    }
}
#endif
