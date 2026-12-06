import MapKit
import UIKit

final class WHMAppleMaps {
    private typealias Place = TailingNavigationSession.Place
    private typealias Presentation = TailingNavigationSession.MapPresentation
    private let log: (String) -> Void
    private var completions: [UUID: MKLocalSearchCompletion] = [:]

    private init(log: @escaping (String) -> Void) {
        self.log = log
    }

    static func makeSession(log: @escaping (String) -> Void) -> TailingNavigationSession {
        let maps = WHMAppleMaps(log: log)
        return TailingNavigationSession(search: maps.search, openMap: maps.open)
    }

    private func search(_ query: String, reply: @escaping ([Place]?) -> Void) -> (() -> Void) {
        completions.removeAll()
        let lookup = Lookup(query: query, log: log) { [weak self] places, suggestions in
            guard let self else { return }
            if let places {
                reply(places)
                return
            }
            guard let suggestions else { reply(nil); return }
            var labels = Set<String>()
            let choices: [Place] = suggestions.compactMap { suggestion in
                let label = Self.spokenName(suggestion.title, area: suggestion.subtitle)
                guard !label.isEmpty, labels.insert(label).inserted else { return nil }
                let id = UUID()
                self.completions[id] = suggestion
                return Place(name: label, location: .completion(id))
            }
            self.log("Bulk 导航地图候选 \(choices.count) 项")
            reply(choices)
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

    private static func spokenName(_ name: String, area: String?) -> String {
        guard let area, !area.isEmpty, !name.contains(area) else { return String(name.prefix(12)) }
        return String(name.prefix(6)) + "，" + String(area.prefix(5))
    }

    private static func coordinates(_ result: MKLocalSearch.Response?) -> [Place] {
        var coordinates = Set<String>()
        return result?.mapItems.compactMap { item -> Place? in
            let point = item.placemark.coordinate
            guard CLLocationCoordinate2DIsValid(point), let name = item.name, !name.isEmpty,
                  coordinates.insert("\(point.latitude),\(point.longitude)").inserted else { return nil }
            let area = item.placemark.thoroughfare ?? item.placemark.sublocality ?? item.placemark.locality
            return Place(name: spokenName(name, area: area), location: .coordinate(latitude: point.latitude, longitude: point.longitude))
        } ?? []
    }

    private static func errorCode(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "无" }
        return "\(error.domain) \(error.code)"
    }

    private final class Lookup: NSObject, MKLocalSearchCompleterDelegate {
        private let query: String
        private let log: (String) -> Void
        private let search: MKLocalSearch
        private var completer: MKLocalSearchCompleter?
        private var delayedBackup: DispatchWorkItem?
        private var searchFinished = false
        private var searchSucceeded = false
        private var backupFinished = false
        private var reply: (([Place]?, [MKLocalSearchCompletion]?) -> Void)?

        init(query: String, log: @escaping (String) -> Void,
             reply: @escaping ([Place]?, [MKLocalSearchCompletion]?) -> Void) {
            self.query = query
            self.log = log
            self.reply = reply
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            search = MKLocalSearch(request: request)
        }

        func start() {
            let backup = DispatchWorkItem { [weak self] in self?.startBackup() }
            delayedBackup = backup
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: backup)
            search.start { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, let reply = self.reply else { return }
                    let places = WHMAppleMaps.coordinates(result)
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
            let completer = MKLocalSearchCompleter()
            completer.delegate = self
            self.completer = completer
            completer.queryFragment = query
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
