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
        var firstFrame: ((WHMDashboardPeer) -> Void)?
        var failed: ((TimeInterval?) -> Void)?
        var waits = 0
        var failures: [TimeInterval?] = []
        var stops = 0
        lazy var recovery = WHMOutputRecovery(queue: queue, retryInterval: 0.01, recoveryWindow: 0.5,
            currentAddress: { self.address }, startOutput: { ip, peer, firstFrame, failed in
                self.starts.append((ip, peer))
                self.firstFrame = firstFrame
                self.failed = failed
            }, stopOutput: { self.stops += 1 }, onWaiting: { self.waits += 1 },
            onFailure: { self.failures.append($0) })

        func wait(_ condition: () -> Bool) {
            let limit = ProcessInfo.processInfo.systemUptime + 3
            while !queue.sync(execute: condition) {
                precondition(ProcessInfo.processInfo.systemUptime < limit, "Timed out waiting for output state")
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        func start() { queue.sync { recovery.start(localAddress: "192.168.49.10") } }
    }

    static func main() {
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
