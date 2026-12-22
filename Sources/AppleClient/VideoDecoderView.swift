import AVFoundation
import CoreMedia
import os
import SharedCore
import SwiftUI
import VideoToolbox

/// Feeds the locked wire video format (config packet → HVCC length-prefixed NALUs) into an
/// `AVSampleBufferVideoRenderer`. All decode state lives on one serial queue.
final class VideoStreamDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.neosei.client.decode", qos: .userInteractive)
    private var renderer: AVSampleBufferVideoRenderer?
    private var parameterSets: [Data] = []
    private var formatDescription: CMVideoFormatDescription?
    private var needsKeyframe = true
    private var lastIDRRequest = DispatchTime(uptimeNanoseconds: 0)
    private var renderedFrames = 0
    private var failuresForCurrentFormat = 0
    private var renderedSinceFormatChange = 0
    private let frameSize = OSAllocatedUnfairLock<CGSize?>(initialState: nil)

    /// Pixel size of the picture being decoded, which a resize changes before the host says so.
    var pixelSize: CGSize? { frameSize.withLock { $0 } }

    /// Invoked on the decode queue when the stream cannot continue without a fresh keyframe.
    var onRequestIDR: (@Sendable () -> Void)?
    /// Invoked on the decode queue when the renderer repeatedly fails on the current format (e.g. unsupported 4:4:4).
    var onDecodeFailure: (@Sendable () -> Void)?

    func attach(_ renderer: AVSampleBufferVideoRenderer) {
        queue.sync { self.renderer = renderer }
    }

    /// The picture on screen right now, at the Mac's own resolution.
    func currentImage() -> CGImage? {
        guard let buffer = queue.sync(execute: { renderer?.displayedPixelBuffer() }) else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }

    func ingest(_ frame: MediaReassembler.AssembledFrame) {
        guard frame.kind == .video else { return }
        queue.async { self.process(frame) }
    }

    /// Drops buffered frames and asks for a keyframe right away (returning to the foreground, a
    /// new connection). Never throttled: a request swallowed here leaves the picture frozen.
    func resync() {
        queue.async {
            self.flushAndRequestKeyframe(force: true)
        }
    }

    /// Frames handed to the renderer since the previous call.
    func drainRenderedFrameCount() -> Int {
        queue.sync {
            defer { renderedFrames = 0 }
            return renderedFrames
        }
    }

    private func process(_ frame: MediaReassembler.AssembledFrame) {
        if frame.flags.contains(.config) {
            updateFormat(frame.payload)
            return
        }

        guard let renderer else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            if renderer.status == .failed {
                failuresForCurrentFormat += 1
                renderedSinceFormatChange = 0
                if failuresForCurrentFormat >= 2 {
                    failuresForCurrentFormat = 0
                    onDecodeFailure?()
                }
            }
            flushAndRequestKeyframe()
        }

        let isKeyframe = frame.flags.contains(.keyframe)
        if needsKeyframe && !isKeyframe {
            requestIDR()
            return
        }
        guard let formatDescription,
              let sample = makeSampleBuffer(frame, format: formatDescription, isKeyframe: isKeyframe)
        else { return }

        needsKeyframe = false
        renderer.enqueue(sample)
        renderedFrames += 1
        renderedSinceFormatChange += 1
        if renderedSinceFormatChange >= 5, renderer.status != .failed {
            failuresForCurrentFormat = 0
        }
    }

    private func updateFormat(_ payload: Data) {
        guard let sets = HEVCParameterSetCodec.decode(payload), sets.count >= 3, sets != parameterSets else { return }
        guard let format = Self.makeFormatDescription(sets) else { return }
        let hadPreviousFormat = formatDescription != nil
        parameterSets = sets
        formatDescription = format
        failuresForCurrentFormat = 0
        renderedSinceFormatChange = 0
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        frameSize.withLock { $0 = CGSize(width: Int(dimensions.width), height: Int(dimensions.height)) }
        if hadPreviousFormat {
            // Reset queued decode state on HEVC profile/chroma or resolution switches while keeping the last frame visible.
            renderer?.flush()
            needsKeyframe = true
        }
    }

    private func flushAndRequestKeyframe(force: Bool = false) {
        renderer?.flush()
        needsKeyframe = true
        requestIDR(force: force)
    }

    /// Loss keeps asking on every dropped frame, so those requests go out at most every 300 ms.
    private func requestIDR(force: Bool = false) {
        let now = DispatchTime.now()
        guard force || now.uptimeNanoseconds &- lastIDRRequest.uptimeNanoseconds > 300_000_000 else { return }
        lastIDRRequest = now
        onRequestIDR?()
    }

    private static func makeFormatDescription(_ sets: [Data]) -> CMVideoFormatDescription? {
        let bytes = sets.map { [UInt8]($0) }
        let pointers = bytes.map { set -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            p.initialize(from: set, count: set.count)
            return p
        }
        defer { pointers.forEach { $0.deallocate() } }

        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: bytes.count,
            parameterSetPointers: pointers.map { UnsafePointer($0) },
            parameterSetSizes: bytes.map(\.count),
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &format
        )
        return status == noErr ? format : nil
    }

    private func makeSampleBuffer(
        _ frame: MediaReassembler.AssembledFrame,
        format: CMVideoFormatDescription,
        isKeyframe: Bool
    ) -> CMSampleBuffer? {
        let length = frame.payload.count
        guard length > 0 else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }

        let copied = frame.payload.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(frame.timestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = length
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            Self.set(dict, kCMSampleAttachmentKey_DisplayImmediately, true)
            Self.set(dict, kCMSampleAttachmentKey_NotSync, !isKeyframe)
        }
        return sample
    }

    private static func set(_ dict: CFMutableDictionary, _ key: CFString, _ value: Bool) {
        CFDictionarySetValue(
            dict,
            Unmanaged.passUnretained(key).toOpaque(),
            Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque()
        )
    }
}

/// Drawable size of the stream surface, reported whenever layout or the screen changes.
struct ViewportMetrics: Equatable {
    var pointSize: CGSize
    var scale: CGFloat
    var maximumFramesPerSecond: Int
    /// Shorter side of the whole screen, which the keyboard and a split layout leave alone.
    var screenShortSide: CGFloat

    /// Shortest side from which a screen has room to work on: an iPad, a Mac, an unfolded iPhone Duo.
    static let roomyShortSide: CGFloat = 600

    var isRoomy: Bool { screenShortSide >= Self.roomyShortSide }
}

#if os(iOS)
/// On iOS the video layer lives inside `StreamCanvasView`'s zooming scroll view, which also
/// reports the viewport; only the layer-backed view is defined here.
enum VideoDecoderView {
    final class SampleBufferView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            displayLayer.videoGravity = .resizeAspectFill
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError() }
    }
}
#elseif os(macOS)
struct VideoDecoderView: NSViewRepresentable {
    let decoder: VideoStreamDecoder
    let onMetrics: (ViewportMetrics) -> Void

    func makeNSView(context: Context) -> SampleBufferView {
        let view = SampleBufferView()
        view.onMetrics = onMetrics
        decoder.attach(view.displayLayer.sampleBufferRenderer)
        return view
    }

    func updateNSView(_ view: SampleBufferView, context: Context) {
        view.onMetrics = onMetrics
    }

    final class SampleBufferView: NSView {
        let displayLayer = AVSampleBufferDisplayLayer()
        var onMetrics: ((ViewportMetrics) -> Void)?
        private var lastMetrics: ViewportMetrics?

        override init(frame: NSRect) {
            super.init(frame: frame)
            displayLayer.videoGravity = .resizeAspectFill
            displayLayer.backgroundColor = NSColor.black.cgColor
            wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError() }

        override func makeBackingLayer() -> CALayer { displayLayer }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportMetrics()
        }

        override func layout() {
            super.layout()
            reportMetrics()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            reportMetrics()
        }

        private func reportMetrics() {
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            let metrics = ViewportMetrics(
                pointSize: bounds.size,
                scale: window.backingScaleFactor,
                maximumFramesPerSecond: window.screen?.maximumFramesPerSecond ?? 60,
                screenShortSide: window.screen.map { min($0.frame.width, $0.frame.height) } ?? 0
            )
            guard metrics != lastMetrics else { return }
            lastMetrics = metrics
            onMetrics?(metrics)
        }
    }
}
#endif
