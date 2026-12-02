import MapKit
import UIKit

/// One basemap and viewport for the whole edition. Highlights only change the ink.
struct JournalRouteMap {
    private struct Line {
        let section: String
        let points: [CGPoint]
    }
    static let size = CGSize(width: 348, height: 170)
    let viewport: CGSize
    private let base: UIImage?
    private let lines: [Line]
    private let pins: [JournalRoute.Marker]
    private let dots: [JournalRoute.Marker]
    var names: [String] { pins.flatMap(\.names) }
    var legendEntries: [String] { pins.enumerated().map { "\($0.offset + 1)  \($0.element.name)" } }
    var legend: String { legendEntries.joined(separator: "　·　") }

    @MainActor static func prepare(_ route: JournalRoute, size: CGSize = Self.size) async throws -> Self? {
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
        let snapshot = await JournalMapSnapshot(options: options).load()
        try Task.checkCancellation()
        func pixel(_ point: CLLocationCoordinate2D) -> CGPoint {
            if let snapshot { return snapshot.point(for: point) }
            let p = mapPoint(point)
            return CGPoint(x: (p.x - rect.minX) / rect.width * size.width, y: (p.y - rect.minY) / rect.height * size.height)
        }
        let pins = route.markers(at: stops.map(pixel))
        return Self(viewport: size, base: snapshot?.image, lines: zip(route.paths, paths).map { Line(section: $0.section, points: $1.map(pixel)) },
                    pins: pins.filter(\.numbered), dots: pins.filter { !$0.numbered })
    }

    func hasPath(for section: String) -> Bool { lines.contains { $0.section == section && $0.points.count > 1 } }

    func image(highlighting section: String? = nil, progress: CGFloat = 1) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        return UIGraphicsImageRenderer(size: viewport, format: format).image { drawing in
            let box = CGRect(origin: .zero, size: viewport)
            JournalPalette.tint.setFill()
            drawing.fill(box)
            base?.draw(in: box)
            let ordered = section.map { key in lines.filter { $0.section != key } + lines.filter { $0.section == key } } ?? lines
            // Progress is measured along recorded edges. Each new path starts with a move, preserving gaps.
            let partial = progress < 1 && section != nil
            var remaining: CGFloat = 0
            if partial {
                for line in lines where line.section == section {
                    for (a, b) in zip(line.points, line.points.dropFirst()) { remaining += hypot(b.x - a.x, b.y - a.y) }
                }
                remaining *= max(0, progress)
            }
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
                (partial && active ? UIColor.darkGray.withAlphaComponent(0.40) : color).setStroke()
                path.lineWidth = active ? 2.7 : 1.3
                path.stroke()
                if partial && active && remaining > 0 {
                    let ink = UIBezierPath()
                    ink.move(to: first)
                    for (a, b) in zip(line.points, line.points.dropFirst()) where remaining > 0 {
                        let length = hypot(b.x - a.x, b.y - a.y)
                        let t = length > 0 ? min(1, remaining / length) : 1
                        ink.addLine(to: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                        remaining -= min(remaining, length)
                    }
                    color.setStroke()
                    ink.lineWidth = 3
                    ink.lineCapStyle = .round
                    ink.lineJoinStyle = .round
                    ink.stroke()
                }
            }
            var dotRects: [CGRect] = []
            for dot in dots {
                let active = section.map { key in dot.places.contains { $0.sections.contains(key) } } ?? false
                let radius: CGFloat = active ? 4 : 2.5
                let rect = CGRect(x: dot.point.x - radius, y: dot.point.y - radius, width: 2 * radius, height: 2 * radius)
                dotRects.append(rect.insetBy(dx: -1, dy: -1))
                JournalPalette.accent.withAlphaComponent(active ? 1 : 0.45).setFill()
                UIBezierPath(ovalIn: rect).fill()
            }
            var labels: [CGRect] = []
            let markerRects = pins.map { CGRect(x: $0.point.x - 8, y: $0.point.y - 8, width: 16, height: 16) }
            let occupied = markerRects + dotRects
            for (index, pin) in pins.enumerated() {
                let rect = markerRects[index]
                let active = section.map { key in pin.places.contains { $0.sections.contains(key) } } ?? true
                (active ? JournalPalette.accent : UIColor.darkGray).setFill()
                let circle = UIBezierPath(ovalIn: rect)
                circle.fill()
                UIColor.white.setStroke()
                circle.lineWidth = 1
                circle.stroke()
                let number = String(index + 1) as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: index >= 99 ? 8 : 9), .foregroundColor: UIColor.white]
                let s = number.size(withAttributes: attrs)
                number.draw(at: CGPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2), withAttributes: attrs)
                let name = pin.name as NSString
                let labelAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: JournalPalette.ink]
                let width = ceil(name.size(withAttributes: labelAttrs).width) + 8
                for x in [rect.maxX + 2, rect.minX - width - 2] {
                    let label = CGRect(x: x, y: rect.midY - 8, width: width, height: 16)
                    if box.contains(label) && !occupied.contains(where: { $0.intersects(label) }) && !labels.contains(where: { $0.intersects(label) }) {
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
