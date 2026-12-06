import Foundation

// Drive the production coordinator through one projection and two outages. Only
// the initial start is caller-initiated. No shortcut or foreground events follow.
@main
struct WHMOutputRecoverySmoke {
    final class Fixture {
        let queue = DispatchQueue(label: "test.whm.receiver")
        let peer = WHMDashboardPeer(address: "192.168.49.1", port: 21930, name: "test-dashboard")
        var address: String?
        var starts: [(String, WHMDashboardPeer?)] = []
        var mediaReady: (() -> Void)?
        var sourceOpen = true
        var sourceFeedback: TimeInterval?
        var stalledSources = 0
        var sourceKeyframe: TimeInterval?
        var sourceStarts: [String] = []
        var firstFrame: ((WHMDashboardPeer) -> Void)?
        var failed: ((TimeInterval?) -> Void)?
        var waits = 0
        var failures: [TimeInterval?] = []
        var stops = 0
        lazy var recovery = WHMOutputRecovery(queue: queue, retryInterval: 0.01, recoveryWindow: 0.5,
            keyframeGrace: 0.04,
            sourceState: { .init(channelsOpen: self.sourceOpen, lastKeyframe: self.sourceKeyframe, lastFeedback: self.sourceFeedback) },
            restartSource: { self.sourceStarts.append($0) },
            currentAddress: { self.address }, startOutput: { ip, peer, ready, firstFrame, failed in
                self.mediaReady = ready
                self.starts.append((ip, peer))
                self.firstFrame = firstFrame
                self.failed = failed
            }, stopOutput: { self.stops += 1 }, onWaiting: { self.waits += 1 },
            onSourceStalled: { self.stalledSources += 1 }, onFailure: { self.failures.append($0) })

        func wait(_ condition: () -> Bool) {
            let limit = ProcessInfo.processInfo.systemUptime + 3
            while !queue.sync(execute: condition) {
                precondition(ProcessInfo.processInfo.systemUptime < limit, "Timed out waiting for output state")
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        func start() { queue.sync { recovery.start(localAddress: "192.168.49.10") } }
    }

    static func reconnectWithSource(_ f: Fixture, open: Bool) {
        f.start()
        f.queue.sync {
            f.address = "192.168.49.11"
            f.sourceOpen = open
            f.firstFrame!(f.peer)
            f.failed!(100)
        }
        f.wait { f.starts.count == 2 }
        f.queue.sync { precondition(f.sourceStarts.isEmpty); f.mediaReady!() }
    }

    static func testLostSource() {
        let f = Fixture()
        reconnectWithSource(f, open: false)
        f.wait { f.sourceStarts.count == 1 }
        f.queue.sync {
            precondition(f.sourceStarts == ["192.168.49.11"])
            f.failed!(nil) // Dashboard gave up during the new local handshake.
        }
        f.wait { f.starts.count == 3 }
        f.queue.sync { f.mediaReady!() }
        Thread.sleep(forTimeInterval: 0.07)
        f.queue.sync {
            precondition(f.sourceStarts.count == 1)
            f.sourceOpen = true
            f.sourceKeyframe = ProcessInfo.processInfo.systemUptime
            f.firstFrame!(f.peer)
        }
        f.wait { !f.recovery.isRecovering }
        f.queue.sync { f.recovery.stop() }

        let stalled = Fixture()
        reconnectWithSource(stalled, open: true)
        stalled.wait { stalled.sourceStarts.count == 1 }
        stalled.queue.sync { stalled.recovery.stop() }

        let live = Fixture()
        reconnectWithSource(live, open: true)
        live.queue.sync { live.sourceKeyframe = ProcessInfo.processInfo.systemUptime }
        Thread.sleep(forTimeInterval: 0.08)
        live.queue.sync { precondition(live.sourceStarts.isEmpty); live.firstFrame!(live.peer) }
        live.wait { !live.recovery.isRecovering }
        live.queue.sync { live.recovery.stop() }

        let cancelled = Fixture()
        reconnectWithSource(cancelled, open: true)
        cancelled.queue.sync { cancelled.recovery.stop(); cancelled.mediaReady!() }
        Thread.sleep(forTimeInterval: 0.07)
        cancelled.queue.sync { precondition(cancelled.sourceStarts.isEmpty) }
        print("PASS: rebuild a disconnected or silent CarPlay source only after dashboard negotiation, preserve a live source, ignore stop and late callbacks")
    }

    static func testQuickWiFiRejoin() {
        let f = Fixture()
        f.start()
        f.queue.sync {
            f.address = "192.168.49.10" // Same DHCP lease, no dashboard TCP error.
            f.sourceFeedback = ProcessInfo.processInfo.systemUptime
            f.firstFrame!(f.peer)
        }
        Thread.sleep(forTimeInterval: 0.05)
        f.queue.sync {
            precondition(f.starts.count == 1 && f.stalledSources == 0)
            f.sourceFeedback = ProcessInfo.processInfo.systemUptime - 9
        }
        f.wait { f.starts.count == 2 }
        f.queue.sync {
            precondition(f.sourceOpen && f.stalledSources == 1 && f.waits == 1)
            precondition(f.starts[1].1 == f.peer)
            f.mediaReady!()
        }
        f.wait { f.sourceStarts.count == 1 }
        f.queue.sync {
            f.sourceFeedback = ProcessInfo.processInfo.systemUptime
            f.firstFrame!(f.peer)
        }
        f.wait { !f.recovery.isRecovering }
        Thread.sleep(forTimeInterval: 0.05)
        f.queue.sync {
            precondition(f.stalledSources == 1 && f.starts.count == 2 && f.failures.isEmpty)
            f.recovery.stop()
        }
        print("PASS: a fast Wi-Fi rejoin with unchanged IP and still-open sockets recovers when RTSP feedback disappears")
    }

    static func testAudioInterruptionGrace() {
        let state = WHMOutputRecovery.SourceState(channelsOpen: true, lastKeyframe: nil,
            lastFeedback: 100, audioInterruptionUntil: 120)
        precondition(state.isResponsive(now: 115))
        precondition(!state.isResponsive(now: 120))
        let closed = WHMOutputRecovery.SourceState(channelsOpen: false, lastKeyframe: nil, lastFeedback: 114, audioInterruptionUntil: 120)
        precondition(!closed.isResponsive(now: 115))
        var resumed = state
        resumed.lastFeedback = 119
        precondition(resumed.isResponsive(now: 120))
        print("PASS: a short audio interruption tolerates paused feedback with live channels, and real loss still recovers")
    }

    static func testSilentDecoderRecovery() {
        var progress = WHMDecoderProgress()
        for _ in 0..<5 { precondition(!progress.needsReset(producedImage: false, at: 100)) }
        precondition(!progress.needsReset(producedImage: true, at: 100))
        for _ in 0..<5 { precondition(!progress.needsReset(producedImage: false, at: 101)) }
        precondition(progress.needsReset(producedImage: false, at: 101))
        for _ in 0..<10 { precondition(!progress.needsReset(producedImage: false, at: 101.5)) }
        precondition(progress.needsReset(producedImage: false, at: 102))
        progress.resetPictureCount()
        precondition(!progress.needsReset(producedImage: false, at: 103))
        print("PASS: detect six consecutive pictures with no decoded image, rate-limit rebuilds, and clear the count after a successful decode")
    }

    static func main() {
        testLostSource()
        testQuickWiFiRejoin()
        testAudioInterruptionGrace()
        testSilentDecoderRecovery()
        let f = Fixture()
        f.start()
        f.queue.sync { f.firstFrame!(f.peer); f.failed!(100) }
        f.wait { f.waits == 1 }
        Thread.sleep(forTimeInterval: 0.04)
        f.queue.sync {
            precondition(f.starts.count == 1 && f.failures.isEmpty)
            f.address = "192.168.49.11"
        }
        f.wait { f.starts.count == 2 }
        f.queue.sync {
            precondition(f.starts[1].0 == f.address && f.starts[1].1 == f.peer)
            f.failed!(nil) // DHCP is ready before the dashboard service.
        }
        f.wait { f.starts.count == 3 }
        f.queue.sync { f.firstFrame!(f.peer) }
        Thread.sleep(forTimeInterval: 0.6)
        f.queue.sync {
            precondition(f.starts.count == 3 && f.failures.isEmpty && f.waits == 1)
            f.failed!(200)
        }
        f.wait { f.starts.count == 4 }
        // The dashboard handshake stalls. Expiry must cancel that attempt.
        f.wait { f.failures.count == 1 }
        f.queue.sync {
            precondition(f.failures[0] == 200)
            f.firstFrame!(f.peer)
            f.failed!(nil)
        }
        f.queue.sync { precondition(f.waits == 2 && f.starts.count == 4 && f.failures.count == 1) }

        let stopped = Fixture()
        stopped.start()
        stopped.queue.sync { stopped.firstFrame!(stopped.peer); stopped.failed!(300) }
        stopped.wait { stopped.waits == 1 }
        stopped.queue.sync { stopped.recovery.stop(); stopped.address = "192.168.49.10" }
        Thread.sleep(forTimeInterval: 0.55)
        stopped.queue.sync { precondition(stopped.starts.count == 1 && stopped.failures.isEmpty) }

        let cold = Fixture()
        cold.start()
        cold.queue.sync { cold.failed!(nil) }
        cold.wait { cold.failures.count == 1 }
        cold.queue.sync { precondition(cold.waits == 0 && cold.failures[0] == nil) }
        print("PASS: WHM recovers without a second Wi-Fi event, survives late DHCP and service startup, cancels on stop and expires stalled handshakes")
    }
}
