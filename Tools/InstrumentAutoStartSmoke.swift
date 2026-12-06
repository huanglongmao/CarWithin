// Run with swiftc App/InstrumentAutoStart.swift Tools/InstrumentAutoStartSmoke.swift -o /tmp/auto-start-test
import Foundation

@main
struct InstrumentAutoStartSmoke {
    static func main() {
        let ssid = Data("仪表-WiFi".utf8)
        let target = InstrumentAutoStart.Target(output: 35, localIP: "192.168.49.2", ssid: ssid)
        let otherProfile = InstrumentAutoStart.Target(output: 36, localIP: target.localIP, ssid: ssid)
        let otherIP = InstrumentAutoStart.Target(output: target.output, localIP: "192.168.49.3", ssid: ssid)
        let otherPreset = InstrumentAutoStart.Target(output: target.output, localIP: target.localIP, ssid: Data("Home".utf8))
        let otherAddress = InstrumentAutoStart.Target(output: target.output, localIP: target.localIP,
                                                     ssid: ssid, probeAddress: "192.168.49.9")
        var state = InstrumentAutoStart()
        let initial = state.generation
        for wrong in [nil, Data(), Data("仪表-wifi".utf8), Data("仪表-WiFi ".utf8)] {
            precondition(!state.matchesPreset(wrong, target: target))
        }
        precondition(state.matchesPreset(ssid, target: target))
        for changed in [nil, otherProfile, otherIP, otherPreset, otherAddress] {
            precondition(!state.claim(target, generation: initial, current: changed))
        }
        precondition(state.claim(target, generation: initial, current: target))
        precondition(!state.claim(target, generation: initial, current: target))
        precondition(!state.claim(target, generation: state.generation, current: target))
        state.suppress(target)
        precondition(!state.matchesPreset(nil, target: target) && state.suppressed == target)
        precondition(!state.matchesPreset(otherPreset.ssid, target: target) && state.suppressed == nil)
        precondition(state.matchesPreset(ssid, target: target))
        precondition(state.claim(target, generation: state.generation, current: target))
        let inFlight = state.generation
        state.reset()
        precondition(!state.claim(target, generation: inFlight, current: target))
        precondition(state.claim(target, generation: state.generation, current: target))
        // The phone can receive the same DHCP address before the old five-second read expires.
        state.recordJoin(target, at: 10)
        precondition(state.takeJoinForRecovery(current: target, lastFrame: 8, now: 13) == target)
        precondition(state.takeJoinForRecovery(current: target, lastFrame: 8, now: 14) == nil)
        for delivered in [10.0, 11.0] {
            state.recordJoin(target, at: 10)
            precondition(state.takeJoinForRecovery(current: target, lastFrame: delivered, now: 13) == nil)
        }
        state.recordJoin(target, at: 10)
        precondition(state.takeJoinForRecovery(current: otherIP, lastFrame: nil, now: 11) == nil)
        state.recordJoin(target, at: 10)
        precondition(state.takeJoinForRecovery(current: target, lastFrame: nil, now: 41) == nil)
        state.recordJoin(target, at: 10)
        state.suppress(target)
        precondition(state.takeJoinForRecovery(current: target, lastFrame: nil, now: 11) == nil)
        print("PASS: exact SSID, changed selection/IP, duplicate and stale results, manual stop and Wi-Fi rejoin")
    }
}
