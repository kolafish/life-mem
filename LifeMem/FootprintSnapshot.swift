import MapKit
import SwiftUI

/// Each path is a continuous observation. Keeping paths separate preserves recording gaps.
private struct FootprintDrawing {
    struct Path {
        let mode: TravelMode
        let points: [StoredCoordinate]
    }
    let paths: [Path]
    let stops: [StoredCoordinate]

    init(days: [RouteReviewDay]) {
        let entries = days.flatMap(\.entries)
        paths = entries.filter { $0.stay == nil }.flatMap { entry in
            entry.segments.filter { $0.mode != .stationary }.map { segment in
                Path(mode: segment.mode, points: segment.coordinates.map(StoredCoordinate.init))
            }
        }
        stops = entries.compactMap { $0.visitCoordinate.map(StoredCoordinate.init) }
    }

    init(places: [RoutePlace]) {
        paths = []
        stops = places.map { StoredCoordinate($0.coordinate) }
    }
}

struct FootprintSnapshot: View {
    private enum Source: Hashable {
        case days(UUID, Date?, Date?)
        case places([StoredCoordinate])
    }

    private let source: Source
    private let drawing: () -> FootprintDrawing
    private let wide: Bool
    private let density: Bool

    init(days: [RouteReviewDay], reviewID: UUID, wide: Bool = false, density: Bool = false) {
        // Each review is immutable. All call sites select complete, contiguous days from it.
        source = .days(reviewID, days.first?.date, days.last?.date)
        drawing = { FootprintDrawing(days: days) }
        self.wide = wide
        self.density = density
    }

    init(places: [RoutePlace], wide: Bool) {
        source = .places(places.map { StoredCoordinate($0.coordinate) })
        drawing = { FootprintDrawing(places: places) }
        self.wide = wide
        density = false
    }

    @Environment(\.colorScheme) private var scheme
    @State private var result: (Key, UIImage)?
    private static let images: NSCache<CacheKey, UIImage> = {
        let cache = NSCache<CacheKey, UIImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private struct Key: Hashable {
        let source: Source
        let wide: Bool
        let dark: Bool
        let density: Bool
    }
    private final class CacheKey: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.key == key }
    }

    var body: some View {
        let key = Key(source: source, wide: wide, dark: scheme == .dark, density: density)
        ZStack {
            Color(uiColor: .secondarySystemFill)
            if let result, result.0 == key {
                Image(uiImage: result.1).resizable().scaledToFill()
            } else {
                Image(systemName: "map").foregroundStyle(.secondary)
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .task(id: key) {
            var delay = 5
            while !Task.isCancelled {
                if await load(key) { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                delay = min(delay * 2, 60)
            }
        }
    }

    @MainActor private func load(_ key: Key) async -> Bool {
        let cacheKey = CacheKey(key)
        if let image = Self.images.object(forKey: cacheKey) { result = (key, image); return true }
        if result?.0 != key, let preview = await Self.render(key, drawing: drawing, basemap: false), !Task.isCancelled {
            result = (key, preview.image)
        }
        guard await SnapshotSlots.shared.acquire() else { return true }
        defer { SnapshotSlots.shared.release() }
        if let image = Self.images.object(forKey: cacheKey) { result = (key, image); return true }
        guard !Task.isCancelled, let rendered = await Self.render(key, drawing: drawing), !Task.isCancelled else { return true }
        if rendered.complete, let cg = rendered.image.cgImage {
            Self.images.setObject(rendered.image, forKey: cacheKey, cost: cg.bytesPerRow * cg.height)
        }
        result = (key, rendered.image)
        return rendered.complete
    }

    nonisolated private static func render(_ key: Key, drawing makeDrawing: () -> FootprintDrawing, basemap: Bool = true) async -> (image: UIImage, complete: Bool)? {
        let drawing = makeDrawing()
        let wide = key.wide
        let density = key.density
        let project = RouteMapProjection.standard.coordinate(for:)
        let paths = drawing.paths.map { ($0.mode, $0.points.map { project($0.coordinate) }) }
        let stops = drawing.stops.map { project($0.coordinate) }
        let coordinates = paths.flatMap(\.1) + stops
        guard let first = coordinates.first else { return nil }
        let size = CGSize(width: wide ? 420 : 104, height: wide ? 190 : 100)
        let anchor = MKMapPoint(first)
        var rect = MKMapRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
        for point in coordinates.dropFirst().map(MKMapPoint.init) {
            rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
        }
        let minimum = 300 * MKMapPointsPerMeterAtLatitude(first.latitude)
        let height = max(rect.height, rect.width * size.height / size.width, minimum) * 1.25
        let width = height * size.width / size.height
        rect = .init(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
        let options = MKMapSnapshotter.Options()
        options.mapRect = rect
        options.size = size
        options.scale = 2
        options.pointOfInterestFilter = .excludingAll
        options.traitCollection = UITraitCollection(userInterfaceStyle: key.dark ? .dark : .light)
        let snapshotter = MKMapSnapshotter(options: options)
        let snapshot: MKMapSnapshotter.Snapshot? = basemap ? await withTaskCancellationHandler {
            try? await snapshotter.start()
        } onCancel: { Task { @MainActor in snapshotter.cancel() } } : nil
        guard !Task.isCancelled else { return nil }
        // Offline maps still show the route on a neutral background.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let bitmap = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let bounds = CGRect(origin: .zero, size: size)
            if let snapshot { snapshot.image.draw(in: bounds) }
            else {
                (key.dark ? UIColor.darkGray : UIColor.systemGray6).setFill()
                renderer.fill(bounds)
            }
            func pixel(_ coordinate: CLLocationCoordinate2D) -> CGPoint {
                if let snapshot { return snapshot.point(for: coordinate) }
                let p = MKMapPoint(coordinate)
                return CGPoint(x: (p.x - rect.minX) / rect.width * size.width,
                               y: (p.y - rect.minY) / rect.height * size.height)
            }
            let context = renderer.cgContext
            context.setLineWidth(density ? 6 : wide ? 2 : 2.5)
            context.setLineCap(.round)
            for (mode, coordinates) in paths {
                guard let start = coordinates.first else { continue }
                let color = density ? UIColor(RouteStyle.accent).withAlphaComponent(0.3) : UIColor(mode.mapColor)
                context.setStrokeColor(color.cgColor)
                context.beginPath()
                context.move(to: pixel(start))
                for point in coordinates.dropFirst() { context.addLine(to: pixel(point)) }
                context.strokePath()
                if coordinates.count == 1 {
                    let p = pixel(start)
                    context.setFillColor(color.cgColor)
                    context.fillEllipse(in: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
                }
            }
            context.setFillColor((density ? UIColor(RouteStyle.accent).withAlphaComponent(0.32) : UIColor(RouteStyle.stay)).cgColor)
            for stop in stops {
                let p = pixel(stop)
                context.fillEllipse(in: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
            }
        }
        return (bitmap, snapshot != nil)
    }
}

/// A cancelled row relinquishes its place in the queue as soon as it scrolls away.
@MainActor private final class SnapshotSlots {
    static let shared = SnapshotSlots()
    private var available = 2
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                if let index = self.waiting.firstIndex(where: { $0.id == id }) {
                    self.waiting.remove(at: index).continuation.resume(returning: false)
                }
            }
        }
    }

    func release() {
        if waiting.isEmpty { available += 1 }
        else { waiting.removeFirst().continuation.resume(returning: true) }
    }
}
