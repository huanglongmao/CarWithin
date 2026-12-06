import Foundation

/// EasyConn's PXC Bulk envelope. The receipt and the navigation result travel
/// independently on the instrument-to-phone and phone-to-instrument channels.
enum TailingNavigation {
    static let requestCommand: UInt32 = 0x10340
    static let resultCommand: UInt32 = 0x20140
    static let resultReceiptCommand: UInt32 = 0x20141
    static let maximumPayload = 2048

    typealias Handler = (Request, @escaping () -> Bool, @escaping (Reply) -> Void) -> Void

    struct Request: Decodable, Equatable {
        struct Target: Decodable, Equatable {
            let destination: String?
            let center: String?
            let direction: String?
            let index: Int?
            let value: String?
        }

        let function: String
        let id: String
        let target: [Target]

        enum CodingKeys: String, CodingKey {
            case function = "function_key"
            case id = "request_id"
            case target
        }

        static func read(_ data: Data) -> Request? {
            guard data.count <= maximumPayload, String(data: data, encoding: .utf8) != nil,
                  let request = try? JSONDecoder().decode(Self.self, from: data),
                  validText(request.id, maximumBytes: 64), validText(request.function, maximumBytes: 64),
                  request.target.count <= 1 else { return nil }
            for target in request.target {
                for text in [target.destination, target.center, target.direction, target.value].compactMap({ $0 }) {
                    guard validText(text, maximumBytes: 512) else { return nil }
                }
            }
            return request
        }

        private static func validText(_ text: String, maximumBytes: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                text.utf8.count <= maximumBytes &&
                text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
    }

    struct Reply: Encodable {
        enum Status: String, Encodable { case ok, failed, rejected, unavailable }
        enum Next: String, Encodable { case none, destination, selection }
        enum Candidate: String, Encodable { case none, destination, location }

        let id: String
        let result: Status
        let tts: String
        let next: Next
        let candidate: Candidate
        let count: Int

        init(_ request: Request, _ status: Status, _ text: String,
             next: Next = .none, candidate: Candidate = .none, count: Int = 0) {
            id = request.id
            result = status
            var boundedText = ""
            for character in text {
                guard boundedText.utf8.count + String(character).utf8.count <= 160 else { break }
                if character.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                    boundedText.append(character)
                }
            }
            tts = boundedText
            self.next = next
            self.candidate = candidate
            self.count = count
        }

        enum CodingKeys: String, CodingKey {
            case id = "request_id"
            case result, tts
            case next = "next_action"
            case candidate = "candidate_type"
            case count = "candidate_count"
        }
    }
}

/// One dialog per EasyConn connection. All map operations and dialog updates run on the main queue.
final class TailingNavigationSession {
    struct Place: Equatable {
        let name: String
        var address: String? = nil
        let latitude: Double
        let longitude: Double
    }

    struct CandidatePage {
        let places: [Place]
        let number: Int
        let total: Int
        let expiresAt: TimeInterval
    }

    struct RouteNotice {
        let destination: String
        let submitted: Bool
        let expiresAt: TimeInterval
    }

    enum SearchResult {
        case places([Place])
        case locationUnavailable(authorized: Bool)
    }

    enum MapPresentation { case guidanceRequested, preview, backgroundRequestSubmitted, requiresForeground }

    typealias Search = (String, TailingNavigation.Reply.Candidate, @escaping (SearchResult?) -> Void) -> (() -> Void)
    typealias OpenMap = (Place, @escaping (MapPresentation?) -> Void) -> Void

    private let search: Search
    private let openMap: OpenMap
    private let clock: () -> TimeInterval
    private let showCandidates: (CandidatePage?) -> Void
    private let showRouteNotice: (RouteNotice?) -> Void
    private let pageSize = 3
    private var seen: [(id: String, time: TimeInterval)] = []
    private var places: [Place] = []
    private var candidateType: TailingNavigation.Reply.Candidate = .none
    private var page = 0
    private var candidatesUntil: TimeInterval = 0
    private var pending: UUID?
    private var timeout: DispatchWorkItem?
    private var cancelOperation: (() -> Void)?

    init(search: @escaping Search, openMap: @escaping OpenMap,
         showCandidates: @escaping (CandidatePage?) -> Void = { _ in },
         showRouteNotice: @escaping (RouteNotice?) -> Void = { _ in },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.search = search
        self.openMap = openMap
        self.showCandidates = showCandidates
        self.showRouteNotice = showRouteNotice
        self.clock = clock
    }

    deinit {
        timeout?.cancel()
        if let cancelOperation { DispatchQueue.main.async(execute: cancelOperation) }
    }

    func receive(_ request: TailingNavigation.Request, valid: @escaping () -> Bool,
                 send: @escaping (TailingNavigation.Reply) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, valid() else { return }
            self.handle(request, valid: valid, send: send)
        }
    }

    private func handle(_ request: TailingNavigation.Request, valid: @escaping () -> Bool,
                        send: @escaping (TailingNavigation.Reply) -> Void) {
        guard request.function.hasPrefix("NAVI_") || request.function == "VOICER_START" ||
            request.function == "VOICER_EXIT" else { return }
        let now = clock()
        seen.removeAll { now - $0.time >= 60 }
        guard !seen.contains(where: { $0.id == request.id }) else { return }
        guard seen.count < 64 else {
            if request.function.hasPrefix("NAVI_") {
                send(.init(request, .unavailable, "导航正在处理，请稍后再试"))
            }
            return
        }
        seen.append((request.id, now))

        if request.function == "VOICER_START" || request.function == "VOICER_EXIT" {
            reset()
            if request.function == "VOICER_START" { showRouteNotice(nil) }
            return
        }

        if request.function == "NAVI_CANCEL" {
            let hadDialog = pending != nil || !currentPage.isEmpty
            reset()
            showRouteNotice(nil)
            send(.init(request, hadDialog ? .ok : .unavailable,
                       hadDialog ? "已取消本次查询" : "请在手机地图结束导航"))
            return
        }

        guard pending == nil else {
            send(.init(request, .unavailable, "导航正在处理，请稍后再试"))
            return
        }
        let target = request.target.first
        switch request.function {
        case "NAVI_START":
            showRouteNotice(nil)
            clearCandidates()
            if let destination = target?.destination {
                find(destination, type: .destination, request: request, valid: valid, send: send)
            } else {
                send(.init(request, .ok, "你要去哪？", next: .destination))
            }
        case "NAVI_POI_SEARCH":
            showRouteNotice(nil)
            clearCandidates()
            guard let query = target?.destination else {
                send(.init(request, .rejected, "请说出要搜索的地点"))
                return
            }
            find(query, type: .location, request: request, valid: valid, send: send)
        case "NAVI_DESTINATION_SELECT":
            let options = currentPage
            guard let index = target?.index, index > 0, index <= options.count else {
                send(candidateReply(request, status: .rejected, text: "请先确认可选地点和序号"))
                return
            }
            let place = options[options.startIndex + index - 1]
            launch(place, deadline: 2.3, request: request, valid: valid, send: send)
        case "NAVI_CANDIDATE_PAGE":
            guard !currentPage.isEmpty, let direction = target?.direction,
                  direction == "next" || direction == "previous" else {
                send(candidateReply(request, status: .rejected, text: "请先搜索地点"))
                return
            }
            let nextPage = page + (direction == "next" ? 1 : -1)
            guard nextPage >= 0, nextPage * pageSize < places.count else {
                send(candidateReply(request, status: .rejected,
                                    text: direction == "next" ? "已经是最后一页了，去第几个？" : "已经是第一页了，去第几个？"))
                return
            }
            page = nextPage
            candidatesUntil = clock() + 60
            displayCandidates()
            send(candidateReply(request))
        default:
            clearCandidates()
            send(.init(request, .unavailable, "当前地图不支持这个操作"))
        }
    }

    private var currentPage: ArraySlice<Place> {
        guard clock() < candidatesUntil else { return [] }
        let offset = page * pageSize
        return places.dropFirst(offset).prefix(pageSize)
    }

    private func candidateReply(_ request: TailingNavigation.Request, status: TailingNavigation.Reply.Status = .ok,
                                text: String? = nil) -> TailingNavigation.Reply {
        let options = currentPage
        guard !options.isEmpty else {
            return .init(request, status, text ?? "请重新搜索地点")
        }
        let names = options.enumerated().map { offset, place in
            "第\(offset + 1)个\(place.name.prefix(12))"
        }.joined(separator: "，")
        return .init(request, status, text ?? names + "，去第几个？",
                     next: .selection, candidate: candidateType, count: options.count)
    }

    private func find(_ query: String, type: TailingNavigation.Reply.Candidate,
                      request: TailingNavigation.Request, valid: @escaping () -> Bool,
                      send: @escaping (TailingNavigation.Reply) -> Void) {
        let token = UUID()
        let latestReply = ProcessInfo.processInfo.systemUptime + 2.35
        let retry: TailingNavigation.Reply.Next = type == .destination ? .destination : .none
        pending = token
        let finish: (SearchResult?) -> Void = { [weak self] result in
            guard let self, self.pending == token else { return }
            self.endOperation()
            guard valid() else { return }
            guard case .places(let matches) = result else {
                let message: String
                if case .locationUnavailable(let authorized) = result {
                    message = authorized ? "暂未取得当前位置，请稍后重试" : "搜索附近地点需要手机定位，请先允许定位"
                } else {
                    message = "地图查询暂时没有结果，请再说一次地点"
                }
                send(.init(request, .unavailable, message, next: retry))
                return
            }
            guard let first = matches.first else {
                send(.init(request, .failed, "没有找到地点，请换一个地点", next: retry))
                return
            }
            let remaining = latestReply - ProcessInfo.processInfo.systemUptime
            // A late match still has time to become a numbered choice.
            if matches.count == 1, remaining >= 0.55 {
                self.launch(first, deadline: remaining, request: request, valid: valid, send: send)
                return
            }
            self.places = matches
            self.candidateType = type
            self.candidatesUntil = self.clock() + 60
            self.displayCandidates()
            send(self.candidateReply(request))
        }
        let deadline = DispatchWorkItem { finish(nil) }
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: deadline)
        cancelOperation = search(query, type) { matches in
            DispatchQueue.main.async { finish(matches) }
        }
    }

    private func launch(_ place: Place, deadline: TimeInterval,
                        request: TailingNavigation.Request, valid: @escaping () -> Bool,
                        send: @escaping (TailingNavigation.Reply) -> Void) {
        guard valid() else { return }
        guard deadline > 0 else {
            send(candidateReply(request, status: .unavailable, text: "地图响应超时，请再试一次"))
            return
        }
        let token = UUID()
        pending = token
        let finish: (MapPresentation?) -> Void = { [weak self] presentation in
            guard let self, self.pending == token else { return }
            self.endOperation()
            guard valid() else { return }
            switch presentation {
            case .guidanceRequested:
                self.clearCandidates()
                send(.init(request, .ok, "已请求地图开始导航"))
            case .preview:
                self.clearCandidates()
                send(.init(request, .ok, "已请求显示路线，请在地图中开始导航"))
            case .backgroundRequestSubmitted:
                self.clearCandidates()
                self.showRouteNotice(.init(destination: place.name, submitted: true, expiresAt: self.clock() + 6))
                send(.init(request, .ok, "已请求显示路线，如果没有显示，请用 Siri 导航"))
            case .requiresForeground:
                if self.currentPage.isEmpty {
                    self.showRouteNotice(.init(destination: place.name, submitted: false, expiresAt: self.clock() + 6))
                }
                send(self.candidateReply(request, status: .unavailable, text: "请用 Siri 导航，或回到手机投屏应用后重试"))
            case nil:
                send(self.candidateReply(request, status: .unavailable, text: "暂时无法开始导航，请再试一次"))
            }
        }
        let timer = DispatchWorkItem { finish(nil) }
        timeout = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline, execute: timer)
        openMap(place) { presentation in DispatchQueue.main.async { finish(presentation) } }
    }

    private func endOperation() {
        pending = nil
        timeout?.cancel()
        timeout = nil
        let cancel = cancelOperation
        cancelOperation = nil
        cancel?()
    }

    private func clearCandidates() {
        if !places.isEmpty { showCandidates(nil) }
        places.removeAll()
        candidateType = .none
        page = 0
        candidatesUntil = 0
    }

    private func displayCandidates() {
        showCandidates(.init(places: Array(currentPage), number: page + 1,
                             total: (places.count + pageSize - 1) / pageSize, expiresAt: candidatesUntil))
    }

    private func reset() {
        endOperation()
        clearCandidates()
    }
}
