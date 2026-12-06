import Foundation

@main
enum WHMNavigationSmoke {
    final class Fixture {
        var now: TimeInterval = 100
        var searches: [String] = []
        var searchResult: (([TailingNavigationSession.Place]?) -> Void)?
        var opened: [TailingNavigationSession.MapAction] = []
        var openResult = true
        var replies: [TailingNavigation.Reply] = []
        lazy var session = TailingNavigationSession(search: { query, result in
            self.searches.append(query)
            self.searchResult = result
            return {}
        }, openMap: { action, result in
            self.opened.append(action)
            result(self.openResult)
        }, clock: { self.now })

        func request(_ function: String, _ id: String, _ target: [[String: Any]] = [],
                     valid: @escaping () -> Bool = { true }) {
            let data = try! JSONSerialization.data(withJSONObject: ["function_key": function, "request_id": id, "target": target])
            session.receive(TailingNavigation.Request.read(data)!, valid: valid) { self.replies.append($0) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
    }

    static func main() {
        let f = Fixture()
        f.request("VOICER_START", "wake")
        precondition(f.replies.isEmpty)
        f.request("NAVI_START", "ask")
        precondition(f.replies.last?.id == "ask" && f.replies.last?.next == .destination)

        f.request("NAVI_START", "find", [["destination": "广州塔"]])
        f.request("NAVI_START", "find", [["destination": "广州塔"]])
        precondition(f.searches == ["广州塔"])
        let places = (1...5).map { TailingNavigationSession.Place(name: "候选\($0)", latitude: Double($0), longitude: 113) }
        f.searchResult?(places)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.replies.last?.id == "find" && f.replies.last?.count == 3)
        f.request("NAVI_CANDIDATE_PAGE", "page", [["direction": "next"]])
        precondition(f.replies.last?.count == 2)
        f.request("NAVI_DESTINATION_SELECT", "out-of-range", [["index": 3]])
        precondition(f.replies.last?.result == .rejected && f.replies.last?.count == 2)
        f.request("NAVI_DESTINATION_SELECT", "choose", [["index": 2]])
        precondition(f.replies.last?.id == "choose" && f.replies.last?.result == .ok && f.opened == [.route(places[4])])
        f.request("NAVI_CANCEL", "cancel-route")
        precondition(f.replies.last?.result == .unavailable)

        f.request("NAVI_POI_SEARCH", "poi", [["destination": "加油站", "center": "当前位置"]])
        precondition(f.replies.last?.result == .ok && f.opened.last == .nearby("加油站"))
        f.request("NAVI_MAP_ZOOM", "zoom", [["value": "放大"]])
        precondition(f.replies.last?.result == .unavailable)
        f.request("NAVI_START", "ignored", [["destination": "断开的会话"]], valid: { false })
        precondition(f.searches == ["广州塔"])
        f.request("NAVI_START", "pending", [["destination": "广州市"]])
        let delayed = f.searchResult
        f.request("VOICER_EXIT", "exit")
        delayed?([places[0]])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.opened.count == 2 && !f.replies.contains { $0.id == "pending" })

        f.request("NAVI_START", "by-name", [["destination": "上海站"]])
        f.openResult = false
        f.searchResult?(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.opened.last == .directions("上海站") && f.replies.last?.result == .unavailable)

        let oversized = Data(repeating: 32, count: 2049)
        let invalidID = Data(#"{"function_key":"NAVI_START","request_id":"bad\u0000id","target":[]}"#.utf8)
        let invalidIndex = Data(#"{"function_key":"NAVI_DESTINATION_SELECT","request_id":"id","target":[{"index":true}]}"#.utf8)
        precondition([oversized, invalidID, invalidIndex].allSatisfy { TailingNavigation.Request.read($0) == nil })
        print("PASS: Bulk JSON, destination prompt, search, deduplication, numbered candidates, paging, stale reply, and Maps outcome")
    }
}
