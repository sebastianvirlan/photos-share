import MapKit
import SwiftUI

/// Photos on a map, as Places in Photos: they group as you zoom out, and tapping a group shows
/// its photos.
struct PlacesView: View {
    @Environment(AppModel.self) private var app
    let model: LibraryModel
    @State private var picked: Picked?

    struct Picked: Identifiable, Hashable {
        let id = UUID()
        let title: String
        let assets: [Asset]
    }

    var body: some View {
        let located = model.located
        PhotoMap(libraryID: model.id, assets: located, app: app) { assets in
            let places = Dictionary(assets.compactMap(\.place).map { ($0, 1) }, uniquingKeysWith: +)
            let title = places.max { $0.value < $1.value }?.key ?? itemCount(assets.count)
            picked = Picked(title: title, assets: assets.sorted { $0.d < $1.d })
        }
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle("Places")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $picked) { p in
            PhotoGrid(libraryID: model.id, assets: p.assets, downloads: model.detail?.downloads ?? false)
                .navigationTitle(p.title)
                .navigationBarTitleDisplayMode(.inline)
        }
        .overlay {
            if located.isEmpty {
                ContentUnavailableView("No places", systemImage: "map",
                                       description: Text("None of these photos has a location."))
            }
        }
    }
}

/// MapKit's map with a pin per place (photos within ~100 m share one), clustered by MapKit.
private struct PhotoMap: UIViewRepresentable {
    let libraryID: String
    let assets: [Asset]
    let app: AppModel
    let onPick: ([Asset]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.register(PinView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier)
        map.register(PinView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
        context.coordinator.show(assets, on: map)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        if assets.map(\.id) != context.coordinator.ids { context.coordinator.show(assets, on: map) }
    }

    final class Pin: NSObject, MKAnnotation {
        let coordinate: CLLocationCoordinate2D
        let assets: [Asset]
        init(_ coordinate: CLLocationCoordinate2D, _ assets: [Asset]) {
            self.coordinate = coordinate
            self.assets = assets
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: PhotoMap
        var ids: [String] = []
        init(_ parent: PhotoMap) { self.parent = parent }

        func show(_ assets: [Asset], on map: MKMapView) {
            ids = assets.map(\.id)
            map.removeAnnotations(map.annotations)
            var groups: [String: [Asset]] = [:]
            for a in assets {
                guard let g = a.g, g.count == 2 else { continue }
                groups[String(format: "%.3f,%.3f", g[0], g[1]), default: []].append(a)
            }
            let pins = groups.values.map { list in
                Pin(CLLocationCoordinate2D(latitude: list[0].g![0], longitude: list[0].g![1]), list)
            }
            map.addAnnotations(pins)
            map.showAnnotations(pins, animated: false)
            // Room for the photo pins, which stand above their spot.
            map.setVisibleMapRect(map.visibleMapRect, edgePadding: UIEdgeInsets(top: 80, left: 50, bottom: 40, right: 50), animated: false)
        }

        func mapView(_ map: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            let view = map.dequeueReusableAnnotationView(
                withIdentifier: annotation is MKClusterAnnotation
                    ? MKMapViewDefaultClusterAnnotationViewReuseIdentifier
                    : MKMapViewDefaultAnnotationViewReuseIdentifier, for: annotation) as? PinView
            view?.show(Self.assets(of: annotation), libraryID: parent.libraryID, api: parent.app.api)
            return view
        }

        func mapView(_ map: MKMapView, didSelect annotation: MKAnnotation) {
            map.deselectAnnotation(annotation, animated: false)
            let assets = Self.assets(of: annotation)
            if !assets.isEmpty { parent.onPick(assets) }
        }

        static func assets(of annotation: MKAnnotation) -> [Asset] {
            if let cluster = annotation as? MKClusterAnnotation {
                return cluster.memberAnnotations.flatMap { ($0 as? Pin)?.assets ?? [] }
            }
            return (annotation as? Pin)?.assets ?? []
        }
    }
}

/// A pin: the newest photo there, with how many there are.
private final class PinView: MKAnnotationView {
    private let imageView = UIImageView()
    private let badge = UILabel()
    private var shown: String?

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 56, height: 56)
        centerOffset = CGPoint(x: 0, y: -28)
        imageView.frame = bounds
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 10
        imageView.layer.borderWidth = 2
        imageView.layer.borderColor = UIColor.white.cgColor
        imageView.backgroundColor = .secondarySystemFill
        addSubview(imageView)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
        badge.font = .preferredFont(forTextStyle: .caption2).withSize(11)
        badge.adjustsFontForContentSizeCategory = false
        badge.textColor = .white
        badge.backgroundColor = .systemBlue
        badge.textAlignment = .center
        badge.layer.cornerRadius = 9
        badge.clipsToBounds = true
        addSubview(badge)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var annotation: MKAnnotation? {
        didSet { if !(annotation is MKClusterAnnotation) { clusteringIdentifier = "photos" } }
    }

    func show(_ assets: [Asset], libraryID: String, api: API?) {
        if !(annotation is MKClusterAnnotation) { clusteringIdentifier = "photos" }
        displayPriority = .defaultHigh
        let count = assets.count
        badge.isHidden = count < 2
        badge.text = count.formatted()
        badge.sizeToFit()
        let w = max(18, badge.bounds.width + 10)
        badge.frame = CGRect(x: bounds.width - w + 6, y: -6, width: w, height: 18)
        guard let newest = assets.max(by: { $0.d < $1.d }), let api else { return }
        guard shown != newest.u else { return }
        shown = newest.u
        imageView.image = nil
        let url = api.thumbURL(libraryID, newest.u)
        if let hit = ImageLoader.shared.cached(url, maxPixels: 180) { imageView.image = hit; return }
        Task { @MainActor [weak self] in
            let image = await ImageLoader.shared.image(api, url, maxPixels: 180)
            if self?.shown == newest.u { self?.imageView.image = image }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shown = nil
        imageView.image = nil
    }
}
