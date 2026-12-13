import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins

/// Builds the "scan-to-connect" codes the RS5100 reads to connect to this Mac.
///
/// Zebra's pairing barcode is a Code 128 symbol: FNC3, then the prefix "B",
/// then the host's 12-digit Bluetooth address. Core Image's Code 128 filter
/// can't emit FNC3, so the 1D code is encoded here by hand.
enum PairingCode {
    /// The text the scanner needs, e.g. "B001122AABBCC".
    static func payload(forAddress address: String) -> String {
        "B" + address
    }

    /// One pixel per module (and 1 pixel tall): the view scales it up with no
    /// smoothing so every bar stays sharp.
    static func barcodeImage(forAddress address: String) -> CGImage? {
        guard let modules = Code128.modules(for: payload(forAddress: address), leadingFNC3: true)
        else { return nil }
        return render(modules: modules, moduleWidth: 1, height: 1, quietZone: 10)
    }

    /// One pixel per module; the view scales it up with no smoothing.
    static func qrImage(forAddress address: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload(forAddress: address).utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// Draws black/white modules at an exact pixel size so the bars stay sharp.
    static func render(modules: [Bool], moduleWidth: Int, height: Int,
                       quietZone: Int) -> CGImage? {
        let width = (modules.count + quietZone * 2) * moduleWidth
        guard let ctx = makeGrayContext(width: width, height: height) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        for (index, isBar) in modules.enumerated() where isBar {
            ctx.fill(CGRect(x: (index + quietZone) * moduleWidth, y: 0, width: moduleWidth, height: height))
        }
        return ctx.makeImage()
    }
}

/// Minimal Code 128 (code set B) encoder.
enum Code128 {
    /// Bar/space widths for symbol values 0...106 (106 is the stop pattern).
    private static let patterns: [String] = [
        "212222", "222122", "222221", "121223", "121322", "131222", "122213", "122312",
        "132212", "221213", "221312", "231212", "112232", "122132", "122231", "113222",
        "123122", "123221", "223211", "221132", "221231", "213212", "223112", "312131",
        "311222", "321122", "321221", "312212", "322112", "322211", "212123", "212321",
        "232121", "111323", "131123", "131321", "112313", "132113", "132311", "211313",
        "231113", "231311", "112133", "112331", "132131", "113123", "113321", "133121",
        "313121", "211331", "231131", "213113", "213311", "213131", "311123", "311321",
        "331121", "312113", "312311", "332111", "314111", "221411", "431111", "111224",
        "111422", "121124", "121421", "141122", "141221", "112214", "112412", "122114",
        "122411", "142112", "142211", "241211", "221114", "413111", "241112", "134111",
        "111242", "121142", "121241", "114212", "124112", "124211", "411212", "421112",
        "421211", "212141", "214121", "412121", "111143", "111341", "131141", "114113",
        "114311", "411113", "411311", "113141", "114131", "311141", "411131", "211412",
        "211214", "211232", "2331112",
    ]

    private static let startB = 104
    private static let fnc3 = 96
    private static let stop = 106

    /// Returns true for each dark module, false for each light one.
    static func modules(for text: String, leadingFNC3: Bool = false) -> [Bool]? {
        var values = [startB]
        if leadingFNC3 { values.append(fnc3) }
        for scalar in text.unicodeScalars {
            guard (32...127).contains(scalar.value) else { return nil }
            values.append(Int(scalar.value) - 32)
        }

        var checksum = values[0]
        for (position, value) in values.enumerated().dropFirst() {
            checksum += position * value
        }
        values.append(checksum % 103)
        values.append(stop)

        var result: [Bool] = []
        for value in values {
            for (index, width) in patterns[value].enumerated() {
                let isBar = index % 2 == 0
                result.append(contentsOf: repeatElement(isBar, count: Int(String(width))!))
            }
        }
        return result
    }
}
