import CoreImage
import CoreLocation
import MapKit
import UIKit

final class WHMAppleMaps {
    private typealias Place = TailingNavigationSession.Place
    private typealias Presentation = TailingNavigationSession.MapPresentation
    private let log: (String) -> Void
    private lazy var location = SearchLocation()

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    func makeSession(overlay: WHMNavigationOverlay) -> TailingNavigationSession {
        TailingNavigationSession(search: search, openMap: open, showCandidates: overlay.show,
                                 showRouteNotice: overlay.showRouteNotice)
    }

    // Location state is kept for one projection, including an instrument reconnect.
    func beginLocation() { location.begin() }
    func resumeLocation() { location.refresh(requestPermission: false) }
    func endLocation() { location.end() }

    private func search(_ query: String, type: TailingNavigation.Reply.Candidate,
                        reply: @escaping (TailingNavigationSession.SearchResult?) -> Void) -> (() -> Void) {
        location.refresh(requestPermission: true)
        let origin = location.recent
        let nearby = type == .location
        if nearby, origin == nil {
            reply(.locationUnavailable(authorized: location.authorized))
            return {}
        }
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
            reply((places ?? (noMatches ? [] : nil)).map(TailingNavigationSession.SearchResult.places))
        }
        return { search.cancel() }
    }

    private func open(_ place: Place, reply: @escaping (Presentation?) -> Void) {
        let coordinate = CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
        let foreground = UIApplication.shared.applicationState == .active
        if foreground, #available(iOS 18.4, *) {
            var url = URLComponents()
            url.scheme = "https"
            url.host = "maps.apple.com"
            url.path = "/directions"
            url.queryItems = [URLQueryItem(name: "destination", value: "\(coordinate.latitude),\(coordinate.longitude)"),
                              URLQueryItem(name: "mode", value: "driving"), URLQueryItem(name: "start", value: "0")]
            guard let address = url.url else { reply(nil); return }
            UIApplication.shared.open(address, options: [.universalLinksOnly: true]) { [log] opened in
                log("Bulk 导航地图链接 \(opened ? "已接受" : "未接受")")
                reply(opened ? .guidanceRequested : nil)
            }
            return
        }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = place.name
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving],
                        from: nil) { [log] opened in
            log("Bulk 导航地图路线预览 \(foreground ? "前台" : "后台") \(opened ? "已接受" : "未接受")")
            if foreground {
                reply(opened ? .preview : nil)
            } else {
                reply(opened ? .backgroundRequestSubmitted : .requiresForeground)
            }
        }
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
        private var projectionActive = false
        private var updating = false

        override init() {
            super.init()
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyKilometer
            manager.activityType = .automotiveNavigation
            manager.pausesLocationUpdatesAutomatically = false
        }

        var authorized: Bool {
            manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
        }

        var recent: CLLocation? {
            guard projectionActive, updating, authorized else { return nil }
            return [latest, manager.location].compactMap { $0 }.first(where: Self.isRecent)
        }

        func begin() {
            projectionActive = true
            refresh(requestPermission: false)
        }

        func end() {
            projectionActive = false
            stopUpdates()
        }

        func refresh(requestPermission: Bool) {
            guard projectionActive else { return }
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                guard !updating, UIApplication.shared.applicationState == .active else { return }
                manager.allowsBackgroundLocationUpdates = true
                manager.showsBackgroundLocationIndicator = true
                updating = true
                manager.startUpdatingLocation()
            case .notDetermined:
                if requestPermission, UIApplication.shared.applicationState == .active {
                    manager.requestWhenInUseAuthorization()
                }
            default:
                stopUpdates()
            }
        }

        private func stopUpdates() {
            if updating {
                manager.stopUpdatingLocation()
                manager.allowsBackgroundLocationUpdates = false
                updating = false
            }
            latest = nil
        }

        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { refresh(requestPermission: false) }

        func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            guard updating, let valid = locations.last(where: Self.isRecent) else { return }
            latest = valid
        }

        func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
            if (error as? CLError)?.code == .denied { stopUpdates() }
        }

        private static func isRecent(_ location: CLLocation) -> Bool {
            location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= 10_000 &&
                abs(location.timestamp.timeIntervalSinceNow) <= 120 &&
                CLLocationCoordinate2DIsValid(location.coordinate)
        }
    }
}

/// Render once per page on the dialog queue. The encoder reads the immutable image.
final class WHMNavigationOverlay: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (image: CIImage, expiresAt: TimeInterval)?
    private var page: TailingNavigationSession.CandidatePage?
    private var routeNotice: TailingNavigationSession.RouteNotice?
    private var nightMode: Bool

    init(nightMode: Bool) { self.nightMode = nightMode }

    func show(_ page: TailingNavigationSession.CandidatePage?) {
        self.page = page
        if page != nil { routeNotice = nil }
        updateImage()
    }

    func showRouteNotice(_ notice: TailingNavigationSession.RouteNotice?) {
        routeNotice = notice
        updateImage()
    }

    func setNightMode(_ night: Bool) {
        guard nightMode != night else { return }
        nightMode = night
        updateImage()
    }

    private func updateImage() {
        let rendered = page.flatMap { page in
            Self.render(page, nightMode: nightMode).map { (image: CIImage(cgImage: $0), expiresAt: page.expiresAt) }
        } ?? routeNotice.flatMap { notice in
            Self.render(notice, nightMode: nightMode).map { (image: CIImage(cgImage: $0), expiresAt: notice.expiresAt) }
        }
        lock.withLock { current = rendered }
    }

    private static func render(_ notice: TailingNavigationSession.RouteNotice, nightMode: Bool) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: 460, height: 70)
        let panel = UIColor(white: nightMode ? 0.11 : 0.94, alpha: 0.98)
        let text = UIColor(white: nightMode ? 0.98 : 0.09, alpha: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            panel.setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: 18).fill()
            draw(notice.destination, in: CGRect(x: 16, y: 7, width: 428, height: 27),
                 size: 23, weight: .semibold, color: text)
            let detail = notice.submitted ? "若路线未显示，可用 Siri 导航" : "地图未打开，可用 Siri 导航"
            draw(detail, in: CGRect(x: 16, y: 37, width: 428, height: 24), size: 18, color: text)
        }.cgImage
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

    private static func render(_ page: TailingNavigationSession.CandidatePage, nightMode: Bool) -> CGImage? {
        guard !page.places.isEmpty else { return nil }
        let width: CGFloat = 460
        let rowHeight: CGFloat = 64
        let bounds = CGRect(x: 0, y: 0, width: width, height: 87 + rowHeight * CGFloat(page.places.count))
        let panelColor = UIColor(white: nightMode ? 0.11 : 0.94, alpha: 0.98)
        let rowColor = UIColor(white: nightMode ? 0.20 : 1, alpha: 1)
        let titleColor = UIColor(white: nightMode ? 0.98 : 0.09, alpha: 1)
        let detailColor = UIColor(white: nightMode ? 0.78 : 0.32, alpha: 1)
        let badgeColor = nightMode ? UIColor(red: 0.22, green: 0.32, blue: 0.49, alpha: 1)
            : UIColor(red: 0.85, green: 0.91, blue: 1, alpha: 1)
        let numberColor = nightMode ? UIColor(red: 0.84, green: 0.91, blue: 1, alpha: 1)
            : UIColor(red: 0.12, green: 0.30, blue: 0.57, alpha: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            panelColor.setFill()
            UIBezierPath(roundedRect: bounds, cornerRadius: 22).fill()
            draw("选择地点", in: CGRect(x: 20, y: 13, width: width - 120, height: 30), size: 24, weight: .semibold, color: titleColor)
            if page.total > 1 {
                draw("\(page.number) / \(page.total)", in: CGRect(x: width - 111, y: 17, width: 90, height: 23),
                     size: 16, color: detailColor, alignment: .right)
            }
            for (index, place) in page.places.enumerated() {
                let y = 48 + CGFloat(index) * rowHeight
                rowColor.setFill()
                UIBezierPath(roundedRect: CGRect(x: 9, y: y, width: width - 18, height: rowHeight - 5), cornerRadius: 14).fill()
                let number = CGRect(x: 20, y: y + 13, width: 32, height: 32)
                badgeColor.setFill()
                UIBezierPath(roundedRect: number, cornerRadius: 10).fill()
                draw(String(index + 1), in: number.offsetBy(dx: 0, dy: 4), size: 20, weight: .semibold, color: numberColor, alignment: .center)
                let titleY = place.address == nil ? y + 16 : y + 7
                draw(place.name, in: CGRect(x: 64, y: titleY, width: width - 84, height: 28), size: 22, weight: .medium, color: titleColor)
                if let address = place.address {
                    draw(address, in: CGRect(x: 64, y: y + 34, width: width - 84, height: 21), size: 16, color: detailColor)
                }
            }
            let prompt = page.total > 1 ? "说出编号选择，可说上一页或下一页" : "说出编号选择"
            draw(prompt, in: CGRect(x: 20, y: bounds.height - 28, width: width - 40, height: 21), size: 16, color: detailColor)
        }.cgImage
    }

    private static func draw(_ text: String, in rect: CGRect, size: CGFloat, weight: UIFont.Weight = .regular,
                             color: UIColor, alignment: NSTextAlignment = .left) {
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
