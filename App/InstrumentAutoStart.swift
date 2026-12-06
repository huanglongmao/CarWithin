import Foundation

/// Only the foreground controller owns this state. Probes carry a snapshot across asynchronous calls.
struct InstrumentAutoStart {
    struct Target: Equatable {
        let output: Int
        let localIP: String
        let ssid: Data
        var probeAddress: String? = nil
    }

    private(set) var generation = UUID()
    private(set) var suppressed: Target?
    private var verifiedJoin: (target: Target, uptime: TimeInterval)?

    mutating func invalidate() {
        generation = UUID()
        verifiedJoin = nil
    }

    mutating func reset() {
        invalidate()
        suppressed = nil
    }

    mutating func suppress(_ target: Target?) {
        invalidate()
        suppressed = target
    }

    /// A confirmed departure re-arms the same preset even if DHCP assigns the same IP on return.
    mutating func matchesPreset(_ observedSSID: Data?, target: Target) -> Bool {
        guard let observedSSID, !observedSSID.isEmpty else { return false }
        guard observedSSID == target.ssid else {
            if suppressed == target { suppressed = nil }
            return false
        }
        return true
    }

    mutating func claim(_ target: Target, generation: UUID, current: Target?) -> Bool {
        guard generation == self.generation, target == current, target != suppressed else { return false }
        suppress(target)
        return true
    }

    mutating func recordJoin(_ target: Target, at uptime: TimeInterval) {
        verifiedJoin = (target, uptime)
    }

    /// DHCP can complete before the old TCP read times out. A frame delivered after
    /// the join proves that the output already served this event.
    mutating func takeJoinForRecovery(current: Target?, lastFrame: TimeInterval?, now: TimeInterval) -> Target? {
        defer { verifiedJoin = nil }
        guard let join = verifiedJoin, join.target == current,
              now - join.uptime <= 30, lastFrame.map({ $0 >= join.uptime }) != true else { return nil }
        return join.target
    }
}
