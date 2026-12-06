import Foundation

/// Endpoint and reported HUName of the WHM dashboard that actually received video.
struct WHMDashboardPeer: Equatable {
    let address: String
    let port: UInt16
    let name: String
}

/// Owns one WHM output at a time on the receiver queue. The local CarPlay source
/// and its background session keep running while the dashboard reboots.
final class WHMOutputRecovery {
    typealias StartOutput = (String, WHMDashboardPeer?, @escaping (WHMDashboardPeer) -> Void,
                             @escaping (TimeInterval?) -> Void) -> Void

    private let queue: DispatchQueue
    private let currentAddress: () -> String?
    private let startOutput: StartOutput
    private let stopOutput: () -> Void
    private let onFailure: (TimeInterval?) -> Void
    private let onWaiting: () -> Void
    private let retryInterval: TimeInterval
    private let recoveryWindow: TimeInterval
    private var attempt: UUID?
    private var peer: WHMDashboardPeer?
    private var lastFrame: TimeInterval?
    private var retry: DispatchWorkItem?
    private var expiry: DispatchWorkItem?

    init(queue: DispatchQueue, retryInterval: TimeInterval = 2, recoveryWindow: TimeInterval = 180,
         currentAddress: @escaping () -> String?, startOutput: @escaping StartOutput,
         stopOutput: @escaping () -> Void, onWaiting: @escaping () -> Void,
         onFailure: @escaping (TimeInterval?) -> Void) {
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
        startOutput(localAddress, peer, { [weak self] connectedPeer in
            self?.queue.async { [weak self] in
                guard let self, self.attempt == id else { return }
                self.peer = connectedPeer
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
        lastFrame = nil
        stopOutput()
    }
}
