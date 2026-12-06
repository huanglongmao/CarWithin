import Foundation

/// Endpoint and reported HUName of the WHM dashboard that actually received video.
struct WHMDashboardPeer: Equatable {
    let address: String
    let port: UInt16
    let name: String
}

/// Serializes dashboard and local video source recovery on the receiver queue.
final class WHMOutputRecovery {
    struct SourceState {
        let channelsOpen: Bool
        let lastKeyframe: TimeInterval?
    }

    typealias StartOutput = (String, WHMDashboardPeer?, @escaping () -> Void, @escaping (WHMDashboardPeer) -> Void,
                             @escaping (TimeInterval?) -> Void) -> Void

    private let queue: DispatchQueue
    private let currentAddress: () -> String?
    private let startOutput: StartOutput
    private let stopOutput: () -> Void
    private let onFailure: (TimeInterval?) -> Void
    private let onWaiting: () -> Void
    private let retryInterval: TimeInterval
    private let recoveryWindow: TimeInterval
    private let sourceState: () -> SourceState
    private let restartSource: (String) -> Void
    private let keyframeGrace: TimeInterval
    private var lastSourceRestart: (address: String, at: TimeInterval)?
    var isRecovering: Bool { expiry != nil }
    private var attempt: UUID?
    private var peer: WHMDashboardPeer?
    private var lastFrame: TimeInterval?
    private var retry: DispatchWorkItem?
    private var expiry: DispatchWorkItem?

    init(queue: DispatchQueue, retryInterval: TimeInterval = 2, recoveryWindow: TimeInterval = 180,
         keyframeGrace: TimeInterval = 3, sourceState: @escaping () -> SourceState, restartSource: @escaping (String) -> Void,
         currentAddress: @escaping () -> String?, startOutput: @escaping StartOutput,
         stopOutput: @escaping () -> Void, onWaiting: @escaping () -> Void,
         onFailure: @escaping (TimeInterval?) -> Void) {
        self.keyframeGrace = keyframeGrace
        self.sourceState = sourceState
        self.restartSource = restartSource
        self.queue = queue
        self.currentAddress = currentAddress
        self.startOutput = startOutput
        self.stopOutput = stopOutput
        self.onWaiting = onWaiting
        self.onFailure = onFailure
        self.retryInterval = retryInterval
        self.recoveryWindow = recoveryWindow
    }

    func start(localAddress: String) {
        let id = UUID()
        attempt = id
        let started = ProcessInfo.processInfo.systemUptime
        startOutput(localAddress, peer, { [weak self] in
            self?.queue.async { [weak self] in
                self?.checkSource(attempt: id, address: localAddress, started: started, afterGrace: false)
            }
        }, { [weak self] connectedPeer in
            self?.queue.async { [weak self] in
                guard let self, self.attempt == id else { return }
                self.peer = connectedPeer
                self.lastSourceRestart = nil
                self.expiry?.cancel()
                self.expiry = nil
            }
        }, { [weak self] lastFrame in
            self?.queue.async { [weak self] in
                guard let self, self.attempt == id else { return }
                self.attempt = nil
                if let lastFrame { self.lastFrame = lastFrame }
                self.stopOutput()
                guard self.peer != nil else {
                    self.onFailure(self.lastFrame)
                    return
                }
                if self.expiry == nil {
                    self.onWaiting()
                    let expiry = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        let lastFrame = self.lastFrame
                        self.stop()
                        self.onFailure(lastFrame)
                    }
                    self.expiry = expiry
                    self.queue.asyncAfter(deadline: .now() + self.recoveryWindow, execute: expiry)
                }
                self.scheduleRetry()
            }
        })
    }

    private func checkSource(attempt id: UUID, address: String, started: TimeInterval, afterGrace: Bool) {
        guard attempt == id, isRecovering else { return }
        let source = sourceState()
        if !source.channelsOpen || (afterGrace && (source.lastKeyframe ?? -.infinity) < started) {
            recoverSource(address: address)
        }
        // Also cover a peer that leaves its media connection open while waiting for video.
        queue.asyncAfter(deadline: .now() + (afterGrace ? 45 : keyframeGrace)) { [weak self] in
            self?.checkSource(attempt: id, address: address, started: started, afterGrace: true)
        }
    }

    // A fresh iAP2 request can take up to 45 seconds to reach local RTSP.
    // Several 10-second dashboard handshakes may come and go during that request.
    private func recoverSource(address: String) {
        guard currentAddress() == address else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastSourceRestart, lastSourceRestart.address == address, now - lastSourceRestart.at < 45 { return }
        lastSourceRestart = (address, now)
        restartSource(address)
    }

    private func scheduleRetry() {
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.expiry != nil else { return }
            self.retry = nil
            if let address = self.currentAddress() {
                self.start(localAddress: address)
            } else {
                self.scheduleRetry()
            }
        }
        self.retry = retry
        queue.asyncAfter(deadline: .now() + retryInterval, execute: retry)
    }

    func stop() {
        attempt = nil
        retry?.cancel()
        retry = nil
        expiry?.cancel()
        expiry = nil
        peer = nil
        lastSourceRestart = nil
        lastFrame = nil
        stopOutput()
    }
}
