import MapKit
import SwiftUI

struct RouteMapContainer: View {
    let entries: [RouteReviewEntry]
    let selected: RouteReviewEntry?
    let focusRequest: UUID
    enum Overview { case automatic, dayDetail, compact }
    var overview = Overview.automatic
    var liveTrack: [RouteReviewEntry]? = nil
    var photo: CLLocationCoordinate2D? = nil
    var showsUserLocation = false
    var preview = false
    let selectEntry: (RouteReviewEntry.ID) -> Void

    @Environment(\.currentRouteReview) private var review
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @State private var position: MapCameraPosition = .automatic
    @State private var compactVisits: StayMarkers?

    private struct Viewport: Equatable {
        let selection: RouteReviewEntry.ID?
        let request: UUID
    }

    private struct StayMarkers: Identifiable {
        var stays: [StayEvent]
        var id: StayEvent.ID { stays[0].id }
        var coordinate: CLLocationCoordinate2D { stays[0].coordinate }
    }

    var body: some View {
        let stops = visibleStayMarkers
        let padded = overview == .compact || (overview == .dayDetail && typeSize.isAccessibilitySize)
        return MapReader { proxy in
            Map(position: $position, interactionModes: [.pan, .zoom]) {
                if showsUserLocation { UserAnnotation() }
                ForEach(stops) { group in
                    let name = group.stays.first?.visitName ?? placeResolver.label(near: group.coordinate, names: placeNames)
                    let focused = selected == nil || group.stays.contains { $0.id == selected?.stay?.id }
                    Annotation(name ?? "停留", coordinate: RouteMapProjection.standard.coordinate(for: group.coordinate)) {
                        stayMarker(group, name: name)
                            .opacity(!focused ? 0.7 : 1)
                    }
                    .annotationTitles(focused && name != nil && (overview != .compact || selected != nil) ? .visible : .hidden)
                }
                ForEach((selected == nil ? (liveTrack ?? entries) : entries).filter { $0.stay == nil }) { entry in
                    ForEach(entry.segments) { segment in
                        let coordinates = segment.coordinates
                        if segment.mode != .stationary, coordinates.count > 1 {
                            let focused = selected == nil || selected?.id == entry.id
                            MapPolyline(coordinates: coordinates.map(RouteMapProjection.standard.coordinate(for:)))
                                .stroke(segment.mode.mapColor.opacity(focused ? 1 : 0.4), style: StrokeStyle(
                                    lineWidth: focused ? 4 : 3, lineCap: .round, lineJoin: .round,
                                    dash: segment.mode == .walking ? [5, 6] : []
                                ))
                        } else if let point = coordinates.first, segment.mode != .stationary || entry.kind == .fragment {
                            Annotation("定位点", coordinate: RouteMapProjection.standard.coordinate(for: point)) {
                                Circle().fill(segment.mode.mapColor).frame(width: 8, height: 8)
                            }
                            .annotationTitles(.hidden)
                        }
                    }
                    if photo == nil, selected?.id == entry.id, entry.kind == .trip {
                        tripMarkers(entry)
                    }
                }
                if selected == nil, stops.isEmpty,
                   let first = entries.first(where: { $0.kind == .trip }),
                   let last = entries.last(where: { $0.kind == .trip }) {
                    tripEndpoints(from: first, to: last)
                }
                if let photo {
                    Annotation("拍摄位置", coordinate: RouteMapProjection.standard.coordinate(for: photo), anchor: .bottom) {
                        VStack(spacing: 0) {
                            Label("拍摄位置", systemImage: "camera.fill")
                                .font(.caption.weight(.semibold))
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 9).padding(.vertical, 6)
                                .foregroundStyle(.white).background(.purple, in: .capsule)
                            Rectangle().fill(.purple).frame(width: 2, height: 8)
                            Circle().fill(.purple).frame(width: 6, height: 6)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("拍摄位置")
                        .accessibilityIdentifier("photo-map-pin")
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
            .accessibilityIdentifier(preview ? "day-map-preview" : "daily-route-map")
            .onChange(of: Viewport(selection: selected?.id, request: focusRequest), initial: true) {
                if let photo {
                    position = .region(MKCoordinateRegion(center: RouteMapProjection.standard.coordinate(for: photo),
                                                          latitudinalMeters: 240, longitudinalMeters: 240))
                } else if let selected { position = camera(for: selected) }
                else { position = overviewCamera(padded: padded) }
            }
            .onChange(of: padded ? (review?.id ?? focusRequest) : nil) {
                guard selected == nil, photo == nil, !position.positionedByUser else { return }
                position = overviewCamera(padded: padded)
            }
            .onChange(of: showsUserLocation && entries.isEmpty) {
                guard selected == nil, photo == nil, !position.positionedByUser else { return }
                position = overviewCamera(padded: padded)
            }
            .onChange(of: selected?.endedAt) {
                if photo == nil, let selected, !position.positionedByUser { position = camera(for: selected) }
            }
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                if overview == .compact, let stop = compactStop(at: tap.location, proxy: proxy) {
                    selectCompactStop(stop)
                } else if let id = trip(at: tap.location, proxy: proxy) { selectEntry(id) }
            })
        }
        .confirmationDialog("选择停留", isPresented: Binding(
            get: { compactVisits != nil }, set: { if !$0 { compactVisits = nil } }
        ), presenting: compactVisits) { group in
            ForEach(group.stays) { stay in
                Button(clockRange(stay.startedAt, stay.endedAt)) { selectEntry(.visit(stay.id)) }
                    .accessibilityIdentifier("map-visit-option")
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func compactStop(at tap: CGPoint, proxy: MapProxy) -> StayMarkers? {
        visibleStayMarkers.compactMap { marker -> (StayMarkers, CGFloat)? in
            guard let point = proxy.convert(RouteMapProjection.standard.coordinate(for: marker.coordinate), to: .local),
                  abs(point.x - tap.x) <= 22, abs(point.y - tap.y) <= 22 else { return nil }
            return (marker, hypot(point.x - tap.x, point.y - tap.y))
        }.min { $0.1 < $1.1 }?.0
    }

    private func selectCompactStop(_ group: StayMarkers) {
        if group.stays.count == 1 { selectEntry(.visit(group.id)) }
        else { compactVisits = group }
    }

    private func trip(at tap: CGPoint, proxy: MapProxy) -> RouteReviewEntry.ID? {
        func screenPoint(_ coordinate: CLLocationCoordinate2D) -> CGPoint? {
            proxy.convert(RouteMapProjection.standard.coordinate(for: coordinate), to: .local)
        }
        // Give the visible stay buttons priority where a trip meets a stop.
        if visibleStayMarkers.contains(where: { marker in
            guard let point = screenPoint(marker.coordinate) else { return false }
            return abs(point.x - tap.x) <= 28 && abs(point.y - tap.y) <= 22
        }) { return nil }

        var best: RouteReviewEntry.ID?
        var distance: CGFloat = 20
        for entry in entries where entry.kind == .trip {
            for segment in entry.segments where segment.mode != .stationary {
                var previous: CGPoint?
                for coordinate in segment.coordinates {
                    let point = screenPoint(coordinate)
                    if let a = previous, let b = point {
                        let dx = b.x - a.x, dy = b.y - a.y
                        let squared = dx * dx + dy * dy
                        let t = squared == 0 ? 0 : min(1, max(0, ((tap.x - a.x) * dx + (tap.y - a.y) * dy) / squared))
                        let offset = hypot(tap.x - a.x - t * dx, tap.y - a.y - t * dy)
                        if offset < distance { distance = offset; best = entry.id }
                    }
                    previous = point
                }
            }
        }
        return best
    }

    private var visibleStayMarkers: [StayMarkers] {
        guard let photo else { return stayMarkers }
        return stayMarkers.filter { MKMapPoint(photo).distance(to: MKMapPoint($0.coordinate)) > 18 }
    }

    private var stayMarkers: [StayMarkers] {
        entries.compactMap(\.stay).reduce(into: []) { groups, stay in
            let location = MKMapPoint(stay.coordinate)
            if let index = groups.firstIndex(where: {
                ($0.stays[0].isCandidate == true) == (stay.isCandidate == true) &&
                    $0.stays[0].visitName == stay.visitName && MKMapPoint($0.coordinate).distance(to: location) < 25
            }) {
                groups[index].stays.append(stay)
            } else {
                groups.append(StayMarkers(stays: [stay]))
            }
        }
    }

    private func stayMarker(_ group: StayMarkers, name: String?) -> some View {
        let category = placeNames.category(for: group.coordinate)
        let isSelected = group.stays.contains { $0.id == selected?.stay?.id }
        let stay = group.stays[0]
        let detail: String
        if group.stays.count > 1 {
            let candidates = group.stays.filter { $0.isCandidate == true }.count
            if candidates == 0 { detail = "\(group.stays.count) 次停留" }
            else if candidates == group.stays.count { detail = "\(candidates) 次可能停留" }
            else { detail = "\(group.stays.count - candidates) 次停留 · \(candidates) 次待确认" }
        }
        else if stay.isCandidate == true { detail = "可能停留" }
        else if stay.duration == 0 && stay.endedAt > stay.startedAt { detail = "缺少连续定位" }
        else if stay.explicitlyConfirmedTime != true && stay.duration < 60 && stay.endedAt.timeIntervalSince(stay.startedAt) >= 60 {
            detail = "已观测 " + routeDuration(stay.duration)
        } else { detail = routeDuration(stay.duration) }
        return Group {
            if overview == .compact {
                markerLabel(detail, category: category, selected: isSelected)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { selectCompactStop(group) }
            } else if group.stays.count == 1 {
                Button {
                    selectEntry(.visit(group.id))
                } label: {
                    markerLabel(detail, category: category, selected: isSelected)
                }
                .buttonStyle(.plain)
            } else {
                Menu {
                    ForEach(group.stays) { stay in
                        Button(clockRange(stay.startedAt, stay.endedAt)) { selectEntry(.visit(stay.id)) }
                            .accessibilityIdentifier("map-visit-option")
                    }
                } label: {
                    markerLabel(detail, category: category, selected: isSelected)
                }
            }
        }
        .accessibilityLabel("\(name ?? "停留地点")，\(detail)")
        .accessibilityIdentifier("stay-marker")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @Environment(\.dynamicTypeSize) private var textSize

    private func markerLabel(_ title: String, category: PlaceCategory?, selected: Bool) -> some View {
        Group {
            if (overview == .compact || textSize.isAccessibilitySize) && !selected {
                Image(systemName: category?.symbol ?? "mappin")
            } else { Label(title, systemImage: category?.symbol ?? "mappin") }
        }
            .font(.caption.weight(.semibold).monospacedDigit())
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? RouteStyle.accentFill : RouteStyle.surface, in: .capsule)
            .overlay {
                if !selected {
                    Capsule().strokeBorder(category?.mapColor ?? RouteStyle.stay, lineWidth: 1.5)
                }
            }
            .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private func overviewCamera(padded: Bool) -> MapCameraPosition {
        if entries.isEmpty && showsUserLocation { return .userLocation(fallback: .automatic) }
        guard padded else { return .automatic }
        // Large labels in day detail need more room at the edge than compact markers.
        let coordinates = entries.flatMap { entry in
            entry.visitCoordinate.map { [$0] } ?? entry.segments.flatMap(\.coordinates)
        }
        return camera(fitting: coordinates, padding: overview == .compact ? 1.55 : 2.4)
    }

    private func stayCamera(at coordinate: CLLocationCoordinate2D) -> MapCameraPosition {
        let center = RouteMapProjection.standard.coordinate(for: coordinate)
        return .region(MKCoordinateRegion(center: center, latitudinalMeters: 420, longitudinalMeters: 420))
    }

    private func camera(for entry: RouteReviewEntry) -> MapCameraPosition {
        if let coordinate = entry.visitCoordinate { return stayCamera(at: coordinate) }
        return camera(fitting: entry.segments.flatMap(\.coordinates), padding: 1.55)
    }

    private func camera(fitting coordinates: [CLLocationCoordinate2D], padding: Double) -> MapCameraPosition {
        let projected = coordinates.map(RouteMapProjection.standard.coordinate(for:))
        guard let bounds = RouteMapBounds(projected) else { return .automatic }
        return .region(MKCoordinateRegion(
            center: bounds.region.center,
            span: MKCoordinateSpan(latitudeDelta: min(180, max(0.004, bounds.region.span.latitudeDelta * padding)),
                                   longitudeDelta: min(360, max(0.004, bounds.region.span.longitudeDelta * padding)))
        ))
    }

    @MapContentBuilder
    private func tripEndpoints(from departure: RouteReviewEntry, to arrival: RouteReviewEntry) -> some MapContent {
        if let start = departure.segments.first(where: { $0.mode != .stationary })?.firstCoordinate,
           let end = arrival.segments.last(where: { $0.mode != .stationary })?.lastCoordinate {
            let startName = departure.endpoints.flatMap { $0.startName ?? placeResolver.label(near: $0.start, names: placeNames) }
            let endName = arrival.endpoints.flatMap { $0.endName ?? placeResolver.label(near: $0.end, names: placeNames) }
            let mapStart = RouteMapProjection.standard.coordinate(for: start)
            if MKMapPoint(start).distance(to: MKMapPoint(end)) < 15 {
                Marker(startName ?? endName ?? "起点和终点", systemImage: "flag.checkered", coordinate: mapStart).tint(RouteStyle.accent)
            } else {
                let mapEnd = RouteMapProjection.standard.coordinate(for: end)
                Marker(startName ?? "起点", systemImage: "flag", coordinate: mapStart).tint(RouteStyle.accent)
                Marker(endName ?? "终点", systemImage: "flag.checkered", coordinate: mapEnd).tint(RouteStyle.accent)
            }
        }
    }

    @MapContentBuilder
    private func tripMarkers(_ entry: RouteReviewEntry) -> some MapContent {
        tripEndpoints(from: entry, to: entry)
        let segments = entry.segments.filter { $0.mode != .stationary }
        if let line = segments.max(by: { $0.coordinates.count < $1.coordinates.count })?.coordinates, line.count > 1 {
            let index = (line.count - 1) / 2
            let start = RouteMapProjection.standard.coordinate(for: line[index])
            let end = RouteMapProjection.standard.coordinate(for: line[index + 1])
            let latitude = (start.latitude + end.latitude) / 2
            let longitudeDelta = (end.longitude - start.longitude + 540).truncatingRemainder(dividingBy: 360) - 180
            let longitude = (start.longitude + longitudeDelta / 2 + 540).truncatingRemainder(dividingBy: 360) - 180
            let direction = atan2(longitudeDelta * cos(latitude * .pi / 180), end.latitude - start.latitude)
            Annotation("行进方向", coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11, weight: .bold))
                    .rotationEffect(.radians(direction))
                    .foregroundStyle(.white)
                    .frame(width: 23, height: 23)
                    .background(RouteStyle.accentFill, in: Circle())
            }
            .annotationTitles(.hidden)
        }
    }
}
