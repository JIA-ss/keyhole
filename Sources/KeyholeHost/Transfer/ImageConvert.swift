import Foundation
import ImageIO
import KeyholeCore

/// PNG and TIFF conversion through ImageIO (docs/transfer.md T2.3, T5.3). Nothing is drawn or
/// displayed; a picture that ImageIO cannot decode yields `nil`.
///
/// A small compressed file can declare an enormous bitmap (a few MB of PNG decode to many GiB), so
/// the size of the decoded bitmap is read from the header first, and nothing is decoded beyond
/// `WireLimits.maxImageConvertBytes`.
public enum ImageConvert {
    public enum Conversion: Equatable {
        case converted(Data)
        /// The decoded bitmap would exceed the bound; nothing was decoded.
        case tooLarge
        /// ImageIO cannot read the picture.
        case failed
    }

    public static func isPNG(_ data: Data) -> Bool {
        data.count >= TransferName.pngSignature.count && Array(data.prefix(TransferName.pngSignature.count)) == TransferName.pngSignature
    }

    /// Bytes the decoded bitmap of the first image needs (width x height x 4 components x bytes per
    /// component), read from the header without decoding. `nil` when ImageIO does not report the
    /// dimensions. Saturates instead of overflowing.
    public static func decodedBytes(_ data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let depth = (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
        let perComponent = max(1, (min(max(depth, 1), 64) + 7) / 8)
        let (pixels, o1) = width.multipliedReportingOverflow(by: height)
        let (bytes, o2) = pixels.multipliedReportingOverflow(by: 4 * perComponent)
        return o1 || o2 ? Int.max : bytes
    }

    private static func convert(_ data: Data, to type: String, maxDecodedBytes: Int) -> Conversion {
        guard let decoded = decodedBytes(data) else { return .failed }
        guard decoded <= maxDecodedBytes else { return .tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return .failed }
        // The header and the image may disagree (a second header chunk); the image is what counts.
        let (pixels, overflow) = image.width.multipliedReportingOverflow(by: image.height)
        guard !overflow, pixels <= maxDecodedBytes / 4 else { return .tooLarge }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type as CFString, 1, nil) else { return .failed }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return .failed }
        return .converted(out as Data)
    }

    /// The PNG form of a TIFF (or any picture ImageIO reads), for an offered image.
    public static func pngConversion(fromTIFF data: Data, maxDecodedBytes: Int = WireLimits.maxImageConvertBytes) -> Conversion {
        convert(data, to: "public.png", maxDecodedBytes: maxDecodedBytes)
    }

    /// The TIFF form of an uploaded PNG, for a pasted image.
    public static func tiffConversion(fromPNG data: Data, maxDecodedBytes: Int = WireLimits.maxImageConvertBytes) -> Conversion {
        guard isPNG(data) else { return .failed }
        return convert(data, to: "public.tiff", maxDecodedBytes: maxDecodedBytes)
    }

    public static func png(fromTIFF data: Data) -> Data? {
        if case .converted(let png) = pngConversion(fromTIFF: data) { return png }
        return nil
    }

    public static func tiff(fromPNG data: Data) -> Data? {
        if case .converted(let tiff) = tiffConversion(fromPNG: data) { return tiff }
        return nil
    }
}
