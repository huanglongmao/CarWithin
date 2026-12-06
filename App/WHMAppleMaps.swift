import CoreImage
import CoreLocation
import MapKit
import UIKit

final class WHMAppleMaps {
    private typealias Place = TailingNavigationSession.Place
    private typealias Presentation = TailingNavigationSession.MapPresentation
    private let log: (String) -> Void
    private var completions: [UUID: MKLocalSearchCompletion] = [:]
    private lazy var location = SearchLocation()

    private init(log: @escaping (String) -> Void) {
        self.log = log
    }

    static func makeSession(log: @escaping (String) -> Void,
                            showCandidates: @escaping (TailingNavigationSession.CandidatePage?) -> Void) -> TailingNavigationSession {
        let maps = WHMAppleMaps(log: log)
        DispatchQueue.main.async { [weak maps] in maps?.location.refresh(requestPermission: false) }
        return TailingNavigationSession(search: maps.search, openMap: maps.open, showCandidates: showCandidates)
    }

    private func search(_ query: String, type: TailingNavigation.Reply.Candidate,
                        reply: @escaping ([Place]?) -> Void) -> (() -> Void) {
        completions.removeAll()
        location.refresh(requestPermission: true)
        let origin = location.recent
        let nearby = type == .location
        log("Bulk 导航搜索范围 \(origin == nil ? "未取得手机定位" : nearby ? "当前位置附近" : "优先当前位置")")
        let lookup = Lookup(query: query, origin: origin, nearby: nearby, log: log) { [weak self] places, suggestions in
            guard let self else { return }
            if let places {
                reply(places)
                return
            }
            guard let suggestions else { reply(nil); return }
            var labels = Set<String>()
            let choices: [Place] = suggestions.compactMap { suggestion in
                let name = suggestion.title
                let address = suggestion.subtitle
                guard !name.isEmpty, labels.insert(name + "\n" + address).inserted else { return nil }
                let id = UUID()
                self.completions[id] = suggestion
                return Place(name: name, address: address.isEmpty ? nil : address, location: .completion(id))
            }
            self.log("Bulk 导航地图候选 \(choices.count) 项")
            reply(nearby ? choices : TailingNavigationSession.prioritizeDestinations(choices, query: query))
        }
        lookup.start()
        return { lookup.stop() }
    }

    private func open(_ place: Place, valid: @escaping () -> Bool,
                      reply: @escaping (Presentation?) -> Void) -> (() -> Void) {
        switch place.location {
        case .coordinate(let latitude, let longitude):
            showRoute(to: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), name: place.name, reply: reply)
            return {}
        case .completion(let id):
            guard let completion = completions[id] else { reply(nil); return {} }
            let search = MKLocalSearch(request: MKLocalSearch.Request(completion: completion))
            var active = true
            search.start { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, active, valid() else { return }
                    let matches = Self.coordinates(result)
                    guard matches.count == 1, case .coordinate(let latitude, let longitude) = matches[0].location else {
                        self.log("Bulk 导航所选地点未解析为唯一坐标 \(Self.errorCode(error))")
                        reply(nil)
                        return
                    }
                    self.showRoute(to: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                                   name: matches[0].name, reply: reply)
                }
            }
            return {
                active = false
                search.cancel()
            }
        }
    }

    private func showRoute(to coordinate: CLLocationCoordinate2D, name: String,
                           reply: @escaping (Presentation?) -> Void) {
        if #available(iOS 18.4, *) {
            var url = URLComponents()
            url.scheme = "https"
            url.host = "maps.apple.com"
            url.path = "/directions"
            url.queryItems = [URLQueryItem(name: "destination", value: "\(coordinate.latitude),\(coordinate.longitude)"),
                              URLQueryItem(name: "mode", value: "driving"), URLQueryItem(name: "start", value: "0")]
            guard let address = url.url else { reply(nil); return }
            UIApplication.shared.open(address, options: [.universalLinksOnly: true]) { opened in
                reply(opened ? .guidanceRequested : nil)
            }
            return
        }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = name
        let opened = item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving])
        reply(opened ? .preview : nil)
    }

    private static func coordinates(_ result: MKLocalSearch.Response?) -> [Place] {
        var coordinates = Set<String>()
        return result?.mapItems.compactMap { item -> Place? in
            let point = item.placemark.coordinate
            guard CLLocationCoordinate2DIsValid(point), let name = item.name, !name.isEmpty,
                  coordinates.insert("\(point.latitude),\(point.longitude)").inserted else { return nil }
            let address = [item.placemark.locality, item.placemark.thoroughfare, item.placemark.subThoroughfare]
                .compactMap { $0 }.joined()
            return Place(name: name, address: address.isEmpty || name.contains(address) ? nil : address,
                         location: .coordinate(latitude: point.latitude, longitude: point.longitude))
        } ?? []
    }

    private static func errorCode(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "无" }
        return "\(error.domain) \(error.code)"
    }

    private final class SearchLocation: NSObject, CLLocationManagerDelegate {
        private let manager = CLLocationManager()
        private var latest: CLLocation?
        private var requesting = false

        override init() {
            super.init()
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyKilometer
        }

        var recent: CLLocation? {
            [latest, manager.location].compactMap { $0 }.first {
                $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 10_000 &&
                    abs($0.timestamp.timeIntervalSinceNow) <= 120 && CLLocationCoordinate2DIsValid($0.coordinate)
            }
        }

        func refresh(requestPermission: Bool) {
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                guard !requesting, recent.map({ abs($0.timestamp.timeIntervalSinceNow) > 30 }) ?? true else { return }
                requesting = true
                manager.requestLocation()
            case .notDetermined:
                if requestPermission, UIApplication.shared.applicationState == .active {
                    manager.requestWhenInUseAuthorization()
                }
            default:
                break
            }
        }

        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { refresh(requestPermission: false) }

        func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            latest = locations.last
            requesting = false
        }

        func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { requesting = false }
    }

    private final class Lookup: NSObject, MKLocalSearchCompleterDelegate {
        private let query: String
        private let origin: CLLocation?
        private let nearby: Bool
        private let log: (String) -> Void
        private let search: MKLocalSearch
        private var completer: MKLocalSearchCompleter?
        private var delayedBackup: DispatchWorkItem?
        private var searchFinished = false
        private var searchSucceeded = false
        private var backupFinished = false
        private var reply: (([Place]?, [MKLocalSearchCompletion]?) -> Void)?

        init(query: String, origin: CLLocation?, nearby: Bool, log: @escaping (String) -> Void,
             reply: @escaping ([Place]?, [MKLocalSearchCompletion]?) -> Void) {
            self.query = query
            self.origin = origin
            self.nearby = nearby
            self.log = log
            self.reply = reply
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            if let origin {
                let extent: CLLocationDistance = nearby ? 30_000 : 100_000
                request.region = MKCoordinateRegion(center: origin.coordinate, latitudinalMeters: extent, longitudinalMeters: extent)
            }
            search = MKLocalSearch(request: request)
        }

        func start() {
            let backup = DispatchWorkItem { [weak self] in self?.startBackup() }
            delayedBackup = backup
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: backup)
            search.start { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, let reply = self.reply else { return }
                    let places = self.rank(WHMAppleMaps.coordinates(result))
                    self.searchFinished = true
                    self.searchSucceeded = result != nil || (error as? MKError)?.code == .placemarkNotFound
                    self.log("Bulk 导航坐标搜索 \(places.count) 项，错误 \(WHMAppleMaps.errorCode(error))")
                    if !places.isEmpty {
                        self.stop()
                        reply(places, nil)
                    } else {
                        self.startBackup()
                        self.completeIfEmpty()
                    }
                }
            }
        }

        private func startBackup() {
            guard reply != nil, completer == nil else { return }
            if nearby, origin != nil {
                // Unresolved suggestions cannot be checked against the nearby search radius.
                backupFinished = true
                completeIfEmpty()
                return
            }
            let completer = MKLocalSearchCompleter()
            completer.delegate = self
            if let origin {
                completer.region = MKCoordinateRegion(center: origin.coordinate, latitudinalMeters: 100_000, longitudinalMeters: 100_000)
            }
            self.completer = completer
            completer.queryFragment = query
        }

        private func rank(_ places: [Place]) -> [Place] {
            guard let origin else {
                return nearby ? places : TailingNavigationSession.prioritizeDestinations(places, query: query)
            }
            let ranked = places.compactMap { place -> (place: Place, distance: CLLocationDistance)? in
                guard case .coordinate(let latitude, let longitude) = place.location else { return nil }
                let distance = origin.distance(from: CLLocation(latitude: latitude, longitude: longitude))
                return (place, distance)
            }
            if nearby { return ranked.filter { $0.distance <= 20_000 }.sorted { $0.distance < $1.distance }.map(\.place) }
            let reachable = ranked.filter { $0.distance <= 60_000 }.map(\.place)
            let remote = ranked.filter { $0.distance > 60_000 }.map(\.place)
            return TailingNavigationSession.prioritizeDestinations(reachable, query: query) +
                TailingNavigationSession.prioritizeDestinations(remote, query: query)
        }

        func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
            let suggestions = completer.results
            guard !suggestions.isEmpty else {
                backupFinished = true
                completeIfEmpty()
                return
            }
            guard let reply else { return }
            stop()
            reply(nil, suggestions)
        }

        func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
            log("Bulk 导航候选搜索错误 \(WHMAppleMaps.errorCode(error))")
            backupFinished = true
            completeIfEmpty()
        }

        private func completeIfEmpty() {
            guard searchFinished, backupFinished, let reply else { return }
            let empty: [Place]? = searchSucceeded ? [] : nil
            stop()
            reply(empty, nil)
        }

        func stop() {
            reply = nil
            delayedBackup?.cancel()
            delayedBackup = nil
            search.cancel()
            completer?.delegate = nil
            completer?.cancel()
            completer = nil
        }
    }
}

/// Render once per page on the dialog queue. The encoder reads the immutable image.
final class WHMNavigationOverlay: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (image: CIImage, expiresAt: TimeInterval)?

    func show(_ page: TailingNavigationSession.CandidatePage?) {
        let rendered = page.flatMap { page in
            Self.render(page).map { (image: CIImage(cgImage: $0), expiresAt: page.expiresAt) }
        }
        lock.withLock { current = rendered }
    }

    func image(at time: TimeInterval) -> CIImage? {
        lock.withLock {
            guard let current, time < current.expiresAt else {
                self.current = nil
                return nil
            }
            return current.image
        }
    }

    private static func render(_ page: TailingNavigationSession.CandidatePage) -> CGImage? {
        guard !page.places.isEmpty else { return nil }
        let width: CGFloat = 504
        let rowHeight: CGFloat = 56
        let bounds = CGRect(x: 0, y: 0, width: width, height: 94 + rowHeight * CGFloat(page.places.count))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            UIColor(white: 0.09, alpha: 0.97).setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: 18).fill()
            draw("选择地点", in: CGRect(x: 22, y: 15, width: width - 120, height: 29), size: 23, weight: .semibold)
            if page.total > 1 {
                draw("\(page.number) / \(page.total)", in: CGRect(x: width - 113, y: 20, width: 90, height: 23),
                     size: 17, color: UIColor(white: 0.82, alpha: 1), alignment: .right)
            }
            for (index, place) in page.places.enumerated() {
                let y = 47 + CGFloat(index) * rowHeight
                let number = CGRect(x: 22, y: y + 9, width: 32, height: 32)
                UIColor(red: 0.38, green: 0.66, blue: 1, alpha: 1).setFill()
                UIBezierPath(roundedRect: number, cornerRadius: 9).fill()
                draw(String(index + 1), in: number.offsetBy(dx: 0, dy: 4), size: 20, weight: .semibold,
                     color: .black, alignment: .center)
                let titleY = place.address == nil ? y + 13 : y
                draw(place.name, in: CGRect(x: 67, y: titleY, width: width - 89, height: 28), size: 22, weight: .medium)
                if let address = place.address {
                    draw(address, in: CGRect(x: 67, y: y + 28, width: width - 89, height: 21),
                         size: 16, color: UIColor(white: 0.85, alpha: 1))
                }
            }
            let prompt = page.total > 1 ? "说出序号选择，也可说「上一页」或「下一页」" : "说出序号选择"
            draw(prompt, in: CGRect(x: 22, y: bounds.height - 35, width: width - 44, height: 22),
                 size: 17, color: UIColor(white: 0.85, alpha: 1))
        }.cgImage
    }

    private static func draw(_ text: String, in rect: CGRect, size: CGFloat, weight: UIFont.Weight = .regular,
                             color: UIColor = .white, alignment: NSTextAlignment = .left) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: paragraph
        ]
        NSAttributedString(string: text, attributes: attributes).draw(with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }
}
