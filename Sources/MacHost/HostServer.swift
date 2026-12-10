import AppKit
import CVirtualDisplayBridge
import Observation
import OSLog
import SharedCore
import TransportKit

let hostLog = Logger(subsystem: "com.jerrychaox.neosei.host", category: "host")

/// Serves one client at a time: a virtual display sized to the client, streamed while the session lives.
@MainActor @Observable
final class HostServer {
    private(set) var isHosting = false
    private(set) var connectedClientName: String?
    private(set) var isStreaming = false
    private(set) var currentFPS = 0
    private(set) var currentMbps = 0.0

    @ObservationIgnored private let hostName = Host.current().localizedName ?? "Mac"
    @ObservationIgnored private var server: ControlServer?
    @ObservationIgnored private var session: ControlSession?
    @ObservationIgnored private var display: NSVirtualDisplayHandle?
    @ObservationIgnored private var sender: MediaUDPSender?
    @ObservationIgnored private var pipeline: StreamPipeline?
    @ObservationIgnored private var input: InputInjector?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    /// Display/pipeline reconfiguration awaits across suspension points; chaining keeps hello → resize → resize ordered.
    @ObservationIgnored private var reconfiguration: Task<Void, Never>?

    func setHosting(_ on: Bool) {
        guard on != isHosting else { return }
        if on {
            let server = ControlServer()
            do {
                try server.start(port: NeoseiProtocol.defaultControlPort, serviceName: hostName) { [weak self] session in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.accept(session) } }
                }
            } catch {
                hostLog.error("Control server failed to start: \(error.localizedDescription)")
                return
            }
            self.server = server
        } else {
            endSession()
            server?.stop()
            server = nil
        }
        isHosting = on
    }

    // MARK: - Session

    private func accept(_ newSession: ControlSession) {
        endSession()
        session = newSession
        // Main-queue hops (not Tasks) keep control messages strictly FIFO, which input down/up pairs rely on.
        newSession.start(
            onMessage: { [weak self] message in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(message, from: newSession) } }
            },
            onClose: { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if self?.session === newSession { self?.endSession() }
                    }
                }
            }
        )
    }

    private func handle(_ message: ControlMessage, from source: ControlSession) {
        guard source === session else { return }
        switch message {
        case let .hello(version, clientName, spec, mediaPort):
            guard version == NeoseiProtocol.version, let clientHost = source.remoteHostString else {
                source.send(.bye(reason: "Unsupported protocol"))
                endSession()
                return
            }
            connectedClientName = clientName
            reconfigure { await $0.beginStreaming(spec: spec, clientHost: clientHost, mediaPort: mediaPort, for: source) }
        case let .displayResize(spec):
            reconfigure { await $0.resize(to: spec) }
        case let .input(event):
            input?.inject(event)
        case let .clipboard(text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .requestIDR:
            pipeline?.requestKeyframe()
        case let .ping(nonce, sentAtUs):
            let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            source.send(.pong(nonce: nonce, clientSentAtUs: sentAtUs, serverReceivedAtUs: nowUs))
        case .bye:
            endSession()
        case .welcome, .pong:
            break
        }
    }

    private func endSession() {
        stopPipeline()
        sender?.stop()
        sender = nil
        display?.invalidate()
        display = nil
        input = nil
        session?.close()
        session = nil
        connectedClientName = nil
    }

    // MARK: - Display & Stream

    private func reconfigure(_ step: @escaping @MainActor (HostServer) async -> Void) {
        let previous = reconfiguration
        reconfiguration = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await step(self)
        }
    }

    private func beginStreaming(spec: DisplaySpec, clientHost: String, mediaPort: UInt16, for source: ControlSession) async {
        guard source === session else { return }
        stopPipeline()
        sender?.stop()
        display?.invalidate()

        let handle: NSVirtualDisplayHandle
        do {
            handle = try NSVirtualDisplayHandle.create(
                withName: "Neosei",
                pixelWidth: UInt(spec.pixelWidth),
                pixelHeight: UInt(spec.pixelHeight),
                refreshRate: Double(spec.refreshRate),
                hiDPI: spec.scale >= 2.0
            )
        } catch {
            hostLog.error("Virtual display creation failed: \(error.localizedDescription)")
            source.send(.bye(reason: "Display unavailable"))
            endSession()
            return
        }
        display = handle
        input = InputInjector(displayID: handle.displayID)

        let active = DisplaySpec(
            pixelWidth: Int(handle.pixelWidth),
            pixelHeight: Int(handle.pixelHeight),
            scale: spec.scale,
            refreshRate: spec.refreshRate,
            codec: .hevc
        )
        source.send(.welcome(protocolVersion: NeoseiProtocol.version, hostName: hostName, activeDisplay: active, mediaUDPPort: mediaPort))
        sender = MediaUDPSender(host: clientHost, port: mediaPort)
        await startPipeline()
    }

    private func resize(to spec: DisplaySpec) async {
        guard let handle = display else { return }
        stopPipeline()
        guard handle.applyPixelWidth(UInt(spec.pixelWidth), pixelHeight: UInt(spec.pixelHeight),
                                     refreshRate: Double(spec.refreshRate), hiDPI: spec.scale >= 2.0) else {
            hostLog.error("Virtual display resize to \(spec.pixelWidth)x\(spec.pixelHeight) failed")
            session?.send(.bye(reason: "Resize failed"))
            endSession()
            return
        }
        await startPipeline()
    }

    private func startPipeline() async {
        guard let handle = display, let sender else { return }
        let pipeline: StreamPipeline
        do {
            pipeline = try StreamPipeline(
                displayID: handle.displayID,
                width: Int(handle.pixelWidth),
                height: Int(handle.pixelHeight),
                refreshRate: Int(handle.refreshRate),
                sender: sender
            )
        } catch {
            hostLog.error("Encoder setup failed: \(error.localizedDescription)")
            endSession()
            return
        }
        self.pipeline = pipeline
        do {
            try await pipeline.start()
        } catch {
            hostLog.error("Capture start failed: \(error.localizedDescription)")
            if self.pipeline === pipeline { endSession() }
            return
        }
        guard self.pipeline === pipeline else { return }
        isStreaming = true
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let stats = self.pipeline?.drainStats() else { return }
                self.currentFPS = stats.frames
                self.currentMbps = Double(stats.bytes) * 8 / 1_000_000
            }
        }
    }

    private func stopPipeline() {
        statsTask?.cancel()
        statsTask = nil
        if let pipeline {
            Task { await pipeline.stop() }
        }
        pipeline = nil
        isStreaming = false
        currentFPS = 0
        currentMbps = 0
    }
}
