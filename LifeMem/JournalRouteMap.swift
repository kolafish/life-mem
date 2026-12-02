import MapKit
import UIKit

/// One basemap and viewport for the whole edition. Highlights only change the ink.
struct JournalRouteMap {
    private struct Line {
        let section: String
        let points: [CGPoint]
    }
    private struct Pin {
        let place: JournalRoute.Place
        let point: CGPoint
    }
    static let size = CGSize(width: 348, height: 170)
    private let base: UIImage?
    private let lines: [Line]
    private let pins: [Pin]
    let legend: String

    @MainActor static func prepare(_ route: JournalRoute) async throws -> Self? {
        let project = RouteMapProjection.standard.coordinate(for:)
        let paths = route.paths.map { path in path.points.map { project($0.coordinate) } }
        let stops = route.places.map { project($0.coordinate.coordinate) }
        guard let origin = paths.first?.first ?? stops.first else { return nil }
        let anchor = MKMapPoint(origin)
        let world = MKMapRect.world.width
        func mapPoint(_ coordinate: CLLocationCoordinate2D) -> MKMapPoint {
            let point = MKMapPoint(coordinate)
            let turns = ((anchor.x - point.x) / world).rounded()
            return MKMapPoint(x: point.x + turns * world, y: point.y)
        }
        var bounds = MKMapRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
        func include(_ coordinate: CLLocationCoordinate2D) {
            let p = mapPoint(coordinate)
            bounds = bounds.union(MKMapRect(x: p.x, y: p.y, width: 1, height: 1))
        }
        for path in paths { for point in path { include(point) } }
        for stop in stops { include(stop) }
        let minimum = 300 * MKMapPointsPerMeterAtLatitude(origin.latitude)
        let height = max(bounds.height, bounds.width * size.height / size.width, minimum) * 1.30
        let width = height * size.width / size.height
        let rect = MKMapRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
        let options = MKMapSnapshotter.Options()
        options.mapRect = rect
        options.size = size
        options.scale = 3
        options.pointOfInterestFilter = .excludingAll
        options.traitCollection = UITraitCollection(userInterfaceStyle: .light)
        let renderer = MKMapSnapshotter(options: options)
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            renderer.cancel()
        }
        defer { timeout.cancel() }
        let snapshot = await withTaskCancellationHandler {
            try? await renderer.start()
        } onCancel: { Task { @MainActor in renderer.cancel() } }
        try Task.checkCancellation()
        func pixel(_ point: CLLocationCoordinate2D) -> CGPoint {
            if let snapshot { return snapshot.point(for: point) }
            let p = mapPoint(point)
            return CGPoint(x: (p.x - rect.minX) / rect.width * size.width, y: (p.y - rect.minY) / rect.height * size.height)
        }
        return Self(base: snapshot?.image, lines: zip(route.paths, paths).map { Line(section: $0.section, points: $1.map(pixel)) },
                    pins: zip(route.places, stops).map { Pin(place: $0, point: pixel($1)) }, legend: route.legend)
    }

    func image(highlighting section: String? = nil) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        return UIGraphicsImageRenderer(size: Self.size, format: format).image { drawing in
            let box = CGRect(origin: .zero, size: Self.size)
            JournalPalette.tint.setFill()
            drawing.fill(box)
            base?.draw(in: box)
            let ordered = section.map { key in lines.filter { $0.section != key } + lines.filter { $0.section == key } } ?? lines
            for line in ordered {
                guard let first = line.points.first else { continue }
                let active = section == nil || line.section == section
                let color = active ? JournalPalette.accent : UIColor.darkGray.withAlphaComponent(0.42)
                let path = UIBezierPath()
                path.move(to: first)
                for point in line.points.dropFirst() { path.addLine(to: point) }
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                UIColor.white.withAlphaComponent(0.8).setStroke()
                path.lineWidth = active ? 4.4 : 2.8
                path.stroke()
                color.setStroke()
                path.lineWidth = active ? 2.7 : 1.3
                path.stroke()
            }
            var labels: [CGRect] = []
            let markerRects = pins.map { CGRect(x: $0.point.x - 8, y: $0.point.y - 8, width: 16, height: 16) }
            for (index, pin) in pins.enumerated() {
                let rect = markerRects[index]
                let active = section.map { pin.place.sections.contains($0) } ?? true
                (active ? JournalPalette.accent : UIColor.darkGray).setFill()
                let circle = UIBezierPath(ovalIn: rect)
                circle.fill()
                UIColor.white.setStroke()
                circle.lineWidth = 1
                circle.stroke()
                let number = String(index + 1) as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 9), .foregroundColor: UIColor.white]
                let s = number.size(withAttributes: attrs)
                number.draw(at: CGPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2), withAttributes: attrs)
                let name = pin.place.name as NSString
                let labelAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: JournalPalette.ink]
                let width = ceil(name.size(withAttributes: labelAttrs).width) + 8
                for x in [rect.maxX + 2, rect.minX - width - 2] {
                    let label = CGRect(x: x, y: rect.midY - 8, width: width, height: 16)
                    if box.contains(label) && !(labels + markerRects).contains(where: { $0.intersects(label) }) {
                        UIColor.white.withAlphaComponent(0.9).setFill()
                        UIBezierPath(roundedRect: label, cornerRadius: 4).fill()
                        name.draw(at: CGPoint(x: x + 4, y: label.minY + 1), withAttributes: labelAttrs)
                        labels.append(label)
                        break
                    }
                }
            }
        }
    }
}
