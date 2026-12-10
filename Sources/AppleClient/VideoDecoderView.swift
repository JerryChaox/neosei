import AVFoundation
import CoreMedia
import SharedCore
import SwiftUI

/// Feeds the locked wire video format (config packet → HVCC length-prefixed NALUs) into an
/// `AVSampleBufferVideoRenderer`. All decode state lives on one serial queue.
final class VideoStreamDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.neosei.client.decode", qos: .userInteractive)
    private var renderer: AVSampleBufferVideoRenderer?
    private var parameterSets: [Data] = []
    private var formatDescription: CMVideoFormatDescription?
    private var needsKeyframe = true
    private var lastFrameSeq: UInt32?
    private var lastIDRRequest = DispatchTime(uptimeNanoseconds: 0)
    private var renderedFrames = 0

    /// Invoked on the decode queue when the stream cannot continue without a fresh keyframe.
    var onRequestIDR: (@Sendable () -> Void)?

    func attach(_ renderer: AVSampleBufferVideoRenderer) {
        queue.sync { self.renderer = renderer }
    }

    func ingest(_ frame: MediaReassembler.AssembledFrame) {
        guard frame.kind == .video else { return }
        queue.async { self.process(frame) }
    }

    /// Drops buffered frames and waits for the next keyframe (e.g. after returning to foreground).
    func resync() {
        queue.async { self.flushAndRequestKeyframe() }
    }

    /// Frames handed to the renderer since the previous call.
    func drainRenderedFrameCount() -> Int {
        queue.sync {
            defer { renderedFrames = 0 }
            return renderedFrames
        }
    }

    private func process(_ frame: MediaReassembler.AssembledFrame) {
        let seq = frame.frameSeq
        let gap = lastFrameSeq.map { seq != $0 &+ 1 } ?? false
        lastFrameSeq = seq

        if frame.flags.contains(.config) {
            updateFormat(frame.payload)
            return
        }

        guard let renderer else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            flushAndRequestKeyframe()
        }

        let isKeyframe = frame.flags.contains(.keyframe)
        if gap && !isKeyframe { needsKeyframe = true }
        if needsKeyframe && !isKeyframe {
            requestIDRThrottled()
            return
        }
        guard let formatDescription,
              let sample = makeSampleBuffer(frame, format: formatDescription, isKeyframe: isKeyframe)
        else { return }

        needsKeyframe = false
        renderer.enqueue(sample)
        renderedFrames += 1
    }

    private func updateFormat(_ payload: Data) {
        guard let sets = HEVCParameterSetCodec.decode(payload), sets.count >= 3, sets != parameterSets else { return }
        guard let format = Self.makeFormatDescription(sets) else { return }
        parameterSets = sets
        formatDescription = format
    }

    private func flushAndRequestKeyframe() {
        renderer?.flush()
        needsKeyframe = true
        requestIDRThrottled()
    }

    private func requestIDRThrottled() {
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds &- lastIDRRequest.uptimeNanoseconds > 300_000_000 else { return }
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
}

#if os(iOS)
struct VideoDecoderView: UIViewRepresentable {
    let decoder: VideoStreamDecoder
    var zoom: StreamZoom = StreamZoom()
    let onMetrics: (ViewportMetrics) -> Void

    func makeUIView(context: Context) -> SampleBufferContainerView {
        let view = SampleBufferContainerView()
        view.onMetrics = onMetrics
        decoder.attach(view.videoView.displayLayer.sampleBufferRenderer)
        return view
    }

    func updateUIView(_ view: SampleBufferContainerView, context: Context) {
        view.onMetrics = onMetrics
        view.applyZoom(zoom)
    }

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

    /// Non-transformed outer viewport hosting a GPU-transformed `SampleBufferView`, so pinch-to-zoom
    /// runs directly on CoreAnimation at 120fps without altering `bounds` or triggering host display resize.
    final class SampleBufferContainerView: UIView {
        let videoView = SampleBufferView()
        var onMetrics: ((ViewportMetrics) -> Void)?
        private var lastMetrics: ViewportMetrics?
        private var appliedZoom = StreamZoom()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            isUserInteractionEnabled = false
            addSubview(videoView)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            videoView.bounds = CGRect(origin: .zero, size: bounds.size)
            videoView.center = CGPoint(x: bounds.midX, y: bounds.midY)
            reportMetrics()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportMetrics()
        }

        func applyZoom(_ zoom: StreamZoom) {
            guard zoom != appliedZoom else { return }
            let resetting = zoom == StreamZoom() && appliedZoom.isZoomed
            appliedZoom = zoom
            let transform = CGAffineTransform(translationX: zoom.offset.width, y: zoom.offset.height)
                .scaledBy(x: zoom.scale, y: zoom.scale)
            if resetting {
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
                    self.videoView.transform = transform
                }
            } else {
                videoView.transform = transform
            }
        }

        private func reportMetrics() {
            guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0 else { return }
            let metrics = ViewportMetrics(
                pointSize: bounds.size,
                scale: screen.scale,
                maximumFramesPerSecond: screen.maximumFramesPerSecond
            )
            guard metrics != lastMetrics else { return }
            lastMetrics = metrics
            onMetrics?(metrics)
        }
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
                maximumFramesPerSecond: window.screen?.maximumFramesPerSecond ?? 60
            )
            guard metrics != lastMetrics else { return }
            lastMetrics = metrics
            onMetrics?(metrics)
        }
    }
}
#endif
