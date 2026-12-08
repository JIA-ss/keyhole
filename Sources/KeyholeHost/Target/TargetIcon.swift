import AppKit

/// Reads the same application selected by the target resolver. Rasterize once on startup so
/// requests never invoke AppKit on the networking queue or select a file supplied by a client.
enum TargetIcon {
    static func png(runningPID: pid_t?, bundleID: String?) -> Data? {
        let runningURL = runningPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleURL }
        let bundleURL = runningURL ?? bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        guard let bundleURL, bundleURL.pathExtension.lowercased() == "app" else { return nil }

        let size = 128
        var bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
        guard let source = icon.cgImage(forProposedRect: &bounds, context: nil, hints: nil),
              let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: size, height: size)
        canvas.clear(area)
        canvas.interpolationQuality = .high
        canvas.draw(source, in: area)
        guard let bitmap = canvas.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:])
    }
}
