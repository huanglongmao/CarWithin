import MapKit
import UIKit

enum WHMAppleMaps {
    static func makeSession() -> TailingNavigationSession {
        TailingNavigationSession(search: { query, callback in
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            let search = MKLocalSearch(request: request)
            search.start { result, error in
                if let result {
                    let places = result.mapItems.compactMap { item -> TailingNavigationSession.Place? in
                        let coordinate = item.placemark.coordinate
                        guard CLLocationCoordinate2DIsValid(coordinate), let name = item.name, !name.isEmpty else { return nil }
                        return .init(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude)
                    }
                    callback(places)
                } else if (error as? MKError)?.code == .placemarkNotFound {
                    callback([])
                } else {
                    callback(nil)
                }
            }
            return { search.cancel() }
        }, openMap: { action, callback in
            // Ask Maps to show directions/search. Only Maps can confirm that guidance has started.
            if case .route(let place) = action {
                DispatchQueue.main.async {
                    let coordinate = CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
                    let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
                    item.name = place.name
                    item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving],
                                    completionHandler: callback)
                }
                return
            }
            var url = URLComponents()
            url.scheme = "https"
            url.host = "maps.apple.com"
            url.path = "/"
            switch action {
            case .route:
                return
            case .directions(let destination):
                url.queryItems = [URLQueryItem(name: "daddr", value: destination),
                                  URLQueryItem(name: "dirflg", value: "d")]
            case .nearby(let query):
                url.queryItems = [URLQueryItem(name: "q", value: query)]
            }
            guard let address = url.url else { callback(false); return }
            DispatchQueue.main.async {
                UIApplication.shared.open(address, options: [.universalLinksOnly: true], completionHandler: callback)
            }
        })
    }
}
