import Foundation

@main
enum WHMNavigationSmoke {
    final class Fixture {
        var now: TimeInterval = 100
        var searches: [String] = []
        var searchResult: (([TailingNavigationSession.Place]?) -> Void)?
        var opened: [TailingNavigationSession.Place] = []
        var openResult: TailingNavigationSession.MapPresentation? = .guidanceRequested
        var replies: [TailingNavigation.Reply] = []
        var displayed: TailingNavigationSession.CandidatePage?
        lazy var session = TailingNavigationSession(search: { query, _, result in
            self.searches.append(query)
            self.searchResult = result
            return {}
        }, openMap: { place, _, result in
            self.opened.append(place)
            result(self.openResult)
            return {}
        }, showCandidates: { self.displayed = $0 }, clock: { self.now })

        func request(_ function: String, _ id: String, _ target: [[String: Any]] = [],
                     valid: @escaping () -> Bool = { true }) {
            let data = try! JSONSerialization.data(withJSONObject: ["function_key": function, "request_id": id, "target": target])
            session.receive(TailingNavigation.Request.read(data)!, valid: valid) { self.replies.append($0) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
    }

    static func main() {
        let matchingPlaces = ["香雪儿", "香雪地铁站", "香雪", "香雪公交站"].enumerated().map { index, name in
            TailingNavigationSession.Place(name: name, location: .coordinate(latitude: Double(index), longitude: 113))
        }
        let ranked = TailingNavigationSession.prioritizeDestinations(matchingPlaces, query: "香雪")
        precondition(ranked.map(\.name) == ["香雪", "香雪地铁站", "香雪公交站", "香雪儿"])
        let f = Fixture()
        f.request("VOICER_START", "wake")
        precondition(f.replies.isEmpty)
        f.request("NAVI_START", "ask")
        precondition(f.replies.last?.id == "ask" && f.replies.last?.next == .destination)

        f.request("NAVI_START", "find", [["destination": "广州塔"]])
        f.request("NAVI_START", "find", [["destination": "广州塔"]])
        precondition(f.searches == ["广州塔"])
        let places = (1...5).map { TailingNavigationSession.Place(name: "候选\($0)", location: .coordinate(latitude: Double($0), longitude: 113)) }
        f.searchResult?(places)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.replies.last?.id == "find" && f.replies.last?.count == 3)
        precondition(f.displayed?.number == 1 && f.displayed?.total == 2 && f.displayed?.places == Array(places.prefix(3)))
        f.request("NAVI_CANDIDATE_PAGE", "page", [["direction": "next"]])
        precondition(f.replies.last?.count == 2)
        precondition(f.displayed?.number == 2 && f.displayed?.places == Array(places.suffix(2)) && f.displayed?.expiresAt == f.now + 60)
        f.request("NAVI_DESTINATION_SELECT", "out-of-range", [["index": 3]])
        precondition(f.replies.last?.result == .rejected && f.replies.last?.count == 2)
        f.request("NAVI_DESTINATION_SELECT", "choose", [["index": 2]])
        precondition(f.replies.last?.id == "choose" && f.replies.last?.result == .ok && f.opened == [places[4]])
        precondition(f.replies.last?.tts == "已请求地图开始导航" && f.displayed == nil)
        f.request("NAVI_CANCEL", "cancel-route")
        precondition(f.replies.last?.result == .unavailable)

        f.request("NAVI_POI_SEARCH", "poi", [["destination": "加油站", "center": "当前位置"]])
        f.searchResult?(Array(places.prefix(2)))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.replies.last?.next == .selection && f.replies.last?.candidate == .location && f.opened.count == 1)
        f.openResult = nil
        f.request("NAVI_DESTINATION_SELECT", "poi-failed", [["index": 2]])
        precondition(f.replies.last?.result == .unavailable && f.replies.last?.next == .selection && f.opened.last == places[1])
        precondition(f.displayed?.places == Array(places.prefix(2)))
        f.request("NAVI_MAP_ZOOM", "zoom", [["value": "放大"]])
        precondition(f.replies.last?.result == .unavailable && f.displayed == nil)
        f.request("NAVI_START", "ignored", [["destination": "断开的会话"]], valid: { false })
        precondition(f.searches == ["广州塔", "加油站"])
        f.request("NAVI_START", "pending", [["destination": "广州市"]])
        let delayed = f.searchResult
        f.request("VOICER_EXIT", "exit")
        delayed?([places[0]])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.opened.count == 2 && !f.replies.contains { $0.id == "pending" })

        f.request("NAVI_START", "search-failed", [["destination": "上海站"]])
        f.searchResult?(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.opened.count == 2 && f.replies.last?.result == .unavailable && f.replies.last?.next == .destination)

        f.request("NAVI_START", "slow-search", [["destination": "图书馆"]])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        let suggestions = [TailingNavigationSession.Place(name: "图书馆", location: .completion(UUID()))]
        f.searchResult?(suggestions)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.replies.last?.id == "slow-search" && f.replies.last?.next == .selection && f.opened.count == 2)
        f.openResult = .preview
        f.request("NAVI_DESTINATION_SELECT", "choose-suggestion", [["index": 1]])
        precondition(f.opened.last == suggestions[0] && f.replies.last?.tts == "已打开路线，请在地图中开始导航")

        f.request("NAVI_START", "slow-failed", [["destination": "超时地点"]])
        let afterTimeout = f.searchResult
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.25))
        precondition(f.replies.last?.id == "slow-failed" && f.replies.last?.next == .destination)
        afterTimeout?([places[0]])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(f.opened.count == 3 && f.replies.filter { $0.id == "slow-failed" }.count == 1)

        let oversized = Data(repeating: 32, count: 2049)
        let invalidID = Data(#"{"function_key":"NAVI_START","request_id":"bad\u0000id","target":[]}"#.utf8)
        let invalidIndex = Data(#"{"function_key":"NAVI_DESTINATION_SELECT","request_id":"id","target":[{"index":true}]}"#.utf8)
        precondition([oversized, invalidID, invalidIndex].allSatisfy { TailingNavigation.Request.read($0) == nil })
        print("PASS: Bulk JSON, destination prompt, search, deduplication, numbered candidates, matching display pages, stale reply, and Maps outcome")
    }
}
