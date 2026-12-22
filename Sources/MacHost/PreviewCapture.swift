import CoreImage
import ImageIO
import CVirtualDisplayBridge
import ScreenCaptureKit

/// One-shot JPEG thumbnails of the Mac's screen for the client's Home Stage gallery.
@MainActor
enum PreviewCapture {
    struct Thumbnail { let width: Int; let height: Int; let jpeg: Data }

    private static let context = CIContext()
    private static let quality = 0.72

    static func thumbnail(of pixelBuffer: CVPixelBuffer, maxWidth: Int) -> Thumbnail? {
        encode(CIImage(cvPixelBuffer: pixelBuffer), maxWidth: maxWidth)
    }

    /// Captures the main display, or — on a headless Mac — a short-lived virtual display.
    static func captureScreen(maxWidth: Int, excludingWindowIDs: Set<CGWindowID> = []) async throws -> Thumbnail? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excluded = excludingWindowIDs.isEmpty ? [] : content.windows.filter { excludingWindowIDs.contains($0.windowID) }
        let mainID = CGMainDisplayID()
        if let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first {
            return try await capture(display, excludingWindows: excluded, maxWidth: maxWidth)
        }

        let temporary = try NSVirtualDisplayHandle.create(
            withName: "Neosei Preview", pixelWidth: 1280, pixelHeight: 800, refreshRate: 60, hiDPI: false
        )
        defer { temporary.invalidate() }
        // WindowServer registers a fresh virtual display asynchronously.
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(150))
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == temporary.displayID }) {
                return try await capture(display, excludingWindows: [], maxWidth: maxWidth)
            }
        }
        return nil
    }

    private static func capture(_ display: SCDisplay, excludingWindows: [SCWindow], maxWidth: Int) async throws -> Thumbnail? {
        let filter = SCContentFilter(display: display, excludingWindows: excludingWindows)
        let scale = CGFloat(filter.pointPixelScale)
        let fullWidth = filter.contentRect.width * scale
        let fullHeight = filter.contentRect.height * scale
        // A display with no content rect (asleep or mid-reconfiguration) would divide by zero below.
        guard fullWidth >= 1, fullHeight >= 1 else { return nil }
        let width = min(CGFloat(maxWidth), fullWidth)
        let config = SCStreamConfiguration()
        config.width = Int(width)
        config.height = max(1, Int((fullHeight * width / fullWidth).rounded()))
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return encode(CIImage(cgImage: image), maxWidth: maxWidth)
    }

    private static func encode(_ image: CIImage, maxWidth: Int) -> Thumbnail? {
        var image = image
        if image.extent.width > CGFloat(maxWidth) {
            let factor = CGFloat(maxWidth) / image.extent.width
            image = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        }
        let extent = CGRect(origin: image.extent.origin,
                            size: CGSize(width: image.extent.width.rounded(.down), height: image.extent.height.rounded(.down)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(
                  of: image.cropped(to: extent),
                  colorSpace: colorSpace,
                  options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]
              )
        else { return nil }
        return Thumbnail(width: Int(extent.width), height: Int(extent.height), jpeg: jpeg)
    }
}
