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
        let latitude: Double
        let longitude: Double
    }

    enum MapAction: Equatable {
        case route(Place)
        case directions(String)
        case nearby(String)
    }

    typealias Search = (String, @escaping ([Place]?) -> Void) -> (() -> Void)
    typealias OpenMap = (MapAction, @escaping (Bool) -> Void) -> Void

    private let search: Search
    private let openMap: OpenMap
    private let clock: () -> TimeInterval
    private let pageSize = 3
    private var seen: [(id: String, time: TimeInterval)] = []
    private var places: [Place] = []
    private var page = 0
    private var candidatesUntil: TimeInterval = 0
    private var pending: UUID?
    private var timeout: DispatchWorkItem?
    private var cancelSearch: (() -> Void)?

    init(search: @escaping Search, openMap: @escaping OpenMap,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.search = search
        self.openMap = openMap
        self.clock = clock
    }

    deinit {
        timeout?.cancel()
        if let cancelSearch { DispatchQueue.main.async(execute: cancelSearch) }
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
            return
        }

        if request.function == "NAVI_CANCEL" {
            let hadDialog = pending != nil || !currentPage.isEmpty
            reset()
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
            clearCandidates()
            if let destination = target?.destination {
                find(destination, request: request, valid: valid, send: send)
            } else {
                send(.init(request, .ok, "你要去哪？", next: .destination))
            }
        case "NAVI_POI_SEARCH":
            clearCandidates()
            guard let query = target?.destination else {
                send(.init(request, .rejected, "请说出要搜索的地点"))
                return
            }
            launch(.nearby(query), request: request, valid: valid, send: send)
        case "NAVI_DESTINATION_SELECT":
            let options = currentPage
            guard let index = target?.index, index > 0, index <= options.count else {
                send(candidateReply(request, status: .rejected, text: "请先确认可选地点和序号"))
                return
            }
            let place = options[options.startIndex + index - 1]
            clearCandidates()
            launch(.route(place), request: request, valid: valid, send: send)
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
            send(candidateReply(request))
        default:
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
            "第\(offset + 1)个\(place.name.prefix(10))"
        }.joined(separator: "，")
        return .init(request, status, text ?? names + "，去第几个？",
                     next: .selection, candidate: .destination, count: options.count)
    }

    private func find(_ query: String, request: TailingNavigation.Request, valid: @escaping () -> Bool,
                      send: @escaping (TailingNavigation.Reply) -> Void) {
        let token = UUID()
        pending = token
        let finish: ([Place]?) -> Void = { [weak self] matches in
            guard let self, self.pending == token else { return }
            self.endOperation()
            guard valid() else { return }
            guard let matches else {
                // Maps can still resolve the text after the short EasyConn reply deadline.
                self.launch(.directions(query), request: request, valid: valid, send: send)
                return
            }
            switch matches.count {
            case 0:
                send(.init(request, .failed, "没有找到地点，请换一个地点", next: .destination))
            case 1:
                self.launch(.route(matches[0]), request: request, valid: valid, send: send)
            default:
                self.places = Array(matches.prefix(20))
                self.candidatesUntil = self.clock() + 60
                send(self.candidateReply(request))
            }
        }
        let deadline = DispatchWorkItem { finish(nil) }
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.45, execute: deadline)
        cancelSearch = search(query) { matches in
            DispatchQueue.main.async { finish(matches) }
        }
    }

    private func launch(_ action: MapAction, request: TailingNavigation.Request, valid: @escaping () -> Bool,
                        send: @escaping (TailingNavigation.Reply) -> Void) {
        guard valid() else { return }
        let token = UUID()
        pending = token
        let finish: (Bool) -> Void = { [weak self] opened in
            guard let self, self.pending == token else { return }
            self.endOperation()
            guard valid() else { return }
            if opened {
                if case .nearby = action {
                    send(.init(request, .ok, "已打开地图搜索，请在地图中选择"))
                } else {
                    send(.init(request, .ok, "已打开路线，请在地图中开始导航"))
                }
            } else {
                send(.init(request, .unavailable, "无法打开地图，请在手机上打开地图"))
            }
        }
        let deadline = DispatchWorkItem { finish(false) }
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: deadline)
        openMap(action) { opened in DispatchQueue.main.async { finish(opened) } }
    }

    private func endOperation() {
        pending = nil
        timeout?.cancel()
        timeout = nil
        let cancel = cancelSearch
        cancelSearch = nil
        cancel?()
    }

    private func clearCandidates() {
        places.removeAll()
        page = 0
        candidatesUntil = 0
    }

    private func reset() {
        endOperation()
        clearCandidates()
    }
}
