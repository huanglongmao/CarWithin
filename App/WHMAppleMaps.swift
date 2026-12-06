import CoreImage
import CoreLocation
import MapKit
import UIKit

final class WHMAppleMaps {
    private typealias Place = TailingNavigationSession.Place
    private typealias Presentation = TailingNavigationSession.MapPresentation
    private let log: (String) -> Void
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
        location.refresh(requestPermission: true)
        let origin = location.recent
        let nearby = type == .location
        let extent: CLLocationDistance = nearby ? 30_000 : 100_000
        let region = origin.map { MKCoordinateRegion(center: $0.coordinate, latitudinalMeters: extent, longitudinalMeters: extent) }
        log("Bulk 导航搜索范围 \(region == nil ? "未取得手机定位" : "使用手机位置作为地图搜索中心")")
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let region { request.region = region }
        let search = MKLocalSearch(request: request)
        search.start { [log] result, error in
            let places = result.map(Self.coordinates)
            log("Bulk 导航坐标搜索 \(places?.count ?? 0) 项，错误 \(Self.errorCode(error))")
            let noMatches = (error as? MKError)?.code == .placemarkNotFound
            reply(places ?? (noMatches ? [] : nil))
        }
        return { search.cancel() }
    }

    private func open(_ place: Place, reply: @escaping (Presentation?) -> Void) {
        let coordinate = CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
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
        item.name = place.name
        let opened = item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving])
        reply(opened ? .preview : nil)
    }

    private static func coordinates(_ result: MKLocalSearch.Response) -> [Place] {
        return result.mapItems.compactMap { item -> Place? in
            let point = item.placemark.coordinate
            guard CLLocationCoordinate2DIsValid(point), let name = item.name, !name.isEmpty else { return nil }
            let address = [item.placemark.locality, item.placemark.thoroughfare, item.placemark.subThoroughfare]
                .compactMap { $0 }.joined()
            return Place(name: name, address: address.isEmpty || name.contains(address) ? nil : address,
                         latitude: point.latitude, longitude: point.longitude)
        }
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
