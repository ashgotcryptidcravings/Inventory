import SwiftUI
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Small cross-platform layer so the shared code builds for both macOS and iOS.

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
#else
import UIKit
typealias PlatformImage = UIImage
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
#endif

extension PlatformImage {
    static func load(contentsOf url: URL) -> PlatformImage? {
        #if os(macOS)
        return NSImage(contentsOf: url)
        #else
        return UIImage(contentsOfFile: url.path)
        #endif
    }

    /// JPEG data for saving photos.
    func jpegData(quality: CGFloat) -> Data? {
        #if os(macOS)
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
        #else
        return jpegData(compressionQuality: quality)
        #endif
    }

    var cgImageValue: CGImage? {
        #if os(macOS)
        var rect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return cgImage
        #endif
    }

    /// Whether an SF Symbol with this name exists on this OS version.
    static func symbolExists(_ name: String) -> Bool {
        #if os(macOS)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #else
        return UIImage(systemName: name) != nil
        #endif
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

enum Platform {
    static var isMac: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    /// A short "something went wrong" signal on this device.
    static func errorFeedback() {
        #if os(macOS)
        NSSound.beep()
        #else
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        #endif
    }

    static func successFeedback() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }

    /// Opens a system settings page / URL.
    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
}

/// PNG data for a CGImage, tagged with a resolution so it prints at the right size.
func pngData(from image: CGImage, dpi: CGFloat) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    let properties: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
}

/// A grayscale bitmap context (white background), origin bottom-left.
func makeGrayContext(width: Int, height: Int) -> CGContext? {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
    ctx?.setFillColor(gray: 1, alpha: 1)
    ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx
}

extension View {
    /// The compact text-field date picker on macOS, the compact button on iOS.
    @ViewBuilder
    func platformFieldDatePickerStyle() -> some View {
        #if os(macOS)
        datePickerStyle(.field)
        #else
        datePickerStyle(.compact)
        #endif
    }
}
