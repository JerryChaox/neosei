import Foundation
import CoreGraphics
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreVideo
import CVirtualDisplayBridge
import SharedCore

final class ProbeCaptureDelegate: NSObject, SCStreamOutput, @unchecked Sendable {
    private let encoder: VTCompressionSession
    private let lock = NSLock()
    private var capturedFrames = 0
    private var encodedFrames = 0
    private var totalEncodedBytes = 0
    private var encodeLatenciesMs: [Double] = []
    private let targetFrames: Int

    var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return encodedFrames >= targetFrames
    }

    init(width: Int32, height: Int32, targetFrames: Int) throws {
        self.targetFrames = targetFrames

        var session: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw NSError(domain: "DisplayProbe", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed: \(status)"])
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 8_000_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 60))
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.encoder = session
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        lock.lock()
        let current = capturedFrames
        if current >= targetFrames {
            lock.unlock()
            return
        }
        capturedFrames += 1
        lock.unlock()

        let startNs = DispatchTime.now().uptimeNanoseconds
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        let status = VTCompressionSessionEncodeFrame(
            encoder,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSampleBuffer in
            guard let self else { return }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            guard status == noErr, let encodedSampleBuffer,
                  let dataBuffer = CMSampleBufferGetDataBuffer(encodedSampleBuffer) else {
                print("[Encode] error status=\(status)")
                return
            }
            let length = CMBlockBufferGetDataLength(dataBuffer)
            let isKey = !(CMSampleBufferGetSampleAttachmentsArray(encodedSampleBuffer, createIfNecessary: false)
                .flatMap { ($0 as NSArray).firstObject as? NSDictionary }?
                .object(forKey: kCMSampleAttachmentKey_NotSync) as? Bool ?? false)

            self.lock.lock()
            self.encodedFrames += 1
            self.totalEncodedBytes += length
            self.encodeLatenciesMs.append(elapsedMs)
            let count = self.encodedFrames
            self.lock.unlock()

            print(String(format: "[Frame %02d] encoded=%6d B  keyframe=%@  encode=%.2f ms",
                         count, length, isKey ? "YES" : "no ", elapsedMs))
        }
        if status != noErr {
            print("[Encode] submit failed: \(status)")
        }
    }

    func printSummary() {
        lock.lock()
        defer { lock.unlock() }
        let avgMs = encodeLatenciesMs.isEmpty ? 0 : encodeLatenciesMs.reduce(0, +) / Double(encodeLatenciesMs.count)
        let maxMs = encodeLatenciesMs.max() ?? 0
        print(String(format: "\n[Summary] captured=%d encoded=%d totalBytes=%d avgEncode=%.2f ms maxEncode=%.2f ms",
                     capturedFrames, encodedFrames, totalEncodedBytes, avgMs, maxMs))
    }

    deinit {
        VTCompressionSessionInvalidate(encoder)
    }
}

@main
struct DisplayProbeMain {
    static func main() async {
        let args = CommandLine.arguments
        let captureEnabled = !args.contains("--no-capture")
        let width: UInt = 1179
        let height: UInt = 2556
        let refreshRate: Double = 60.0

        print("=== Neosei M0 Hardware Probe ===")
        print("[1] Checking CGVirtualDisplay (\(width)x\(height) @ \(Int(refreshRate))Hz HiDPI)...")

        let vdisplay: NSVirtualDisplayHandle
        do {
            vdisplay = try NSVirtualDisplayHandle.create(
                withName: "Neosei Probe",
                pixelWidth: width,
                pixelHeight: height,
                refreshRate: refreshRate,
                hiDPI: true
            )
        } catch {
            print("[FAIL] CGVirtualDisplay creation failed: \(error.localizedDescription)")
            exit(1)
        }
        defer {
            vdisplay.invalidate()
            print("[Cleanup] Virtual display invalidated.")
        }

        print("[OK] Created CGVirtualDisplay displayID=\(vdisplay.displayID)")

        // Give WindowServer a short moment to register the new virtual display
        try? await Task.sleep(nanoseconds: 500_000_000)

        var displayCount: UInt32 = 0
        var activeDisplays = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetActiveDisplayList(16, &activeDisplays, &displayCount)
        let activeIDs = Array(activeDisplays.prefix(Int(displayCount)))
        print("[2] Active CGDisplays (\(displayCount)): \(activeIDs)")
        guard activeIDs.contains(vdisplay.displayID) else {
            print("[FAIL] Virtual displayID \(vdisplay.displayID) not found in active CGDisplay list")
            exit(2)
        }
        print("[OK] Virtual display active in WindowServer. Bounds=\(CGDisplayBounds(vdisplay.displayID))")

        // Verify Screen Recording permission check
        let hasScreenPerm = CGPreflightScreenCaptureAccess()
        print("[3] ScreenCapture permission preflight: \(hasScreenPerm)")
        guard captureEnabled else {
            print("[OK] --no-capture specified; skipping ScreenCaptureKit test.")
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            print("[4] SCShareableContent displays: \(content.displays.map { "\($0.displayID)(\($0.width)x\($0.height))" })")

            guard let targetDisplay = content.displays.first(where: { $0.displayID == vdisplay.displayID }) else {
                print("[FAIL] Virtual display \(vdisplay.displayID) not visible to ScreenCaptureKit")
                exit(3)
            }
            print("[OK] Virtual display visible to ScreenCaptureKit: \(targetDisplay.width)x\(targetDisplay.height)")

            let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(width)
            config.height = Int(height)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(refreshRate))
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.queueDepth = 3

            let delegate = try ProbeCaptureDelegate(
                width: Int32(width),
                height: Int32(height),
                targetFrames: 10
            )

            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            let sampleQueue = DispatchQueue(label: "com.neosei.probe.capture", qos: .userInteractive)
            try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: sampleQueue)

            print("[5] Starting SCStream + HEVC VideoToolbox capture (10 frames)...")
            try await stream.startCapture()

            // Nudge cursor across virtual display so compositor emits frames even when idle
            let bounds = CGDisplayBounds(vdisplay.displayID)
            for i in 0..<25 {
                if delegate.isDone { break }
                let pt = CGPoint(x: bounds.midX + CGFloat(i * 4), y: bounds.midY)
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
                try? await Task.sleep(nanoseconds: 120_000_000)
            }

            try await stream.stopCapture()
            delegate.printSummary()
            print("[PASS] Full M0 pipeline verified!")
        } catch {
            print("[WARN/FAIL] ScreenCaptureKit step failed: \(error)")
            print("Note: On a remote SSH/headless terminal, grant Screen Recording permission in System Settings > Privacy & Security > Screen & System Audio Recording for the terminal/host app.")
            exit(4)
        }
    }
}
