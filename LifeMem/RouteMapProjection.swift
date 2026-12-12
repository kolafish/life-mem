// WGS-84-to-GCJ-02 approximation adapted from https://github.com/wandergis/coordTransform.
// Copyright (c) 2015 记忆的残骸
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import CoreLocation
import Foundation
import MapKit

struct RouteMapProjection {
    static let standard = RouteMapProjection(
        coverageURL: Bundle.main.url(forResource: "AMapMainlandCoverage", withExtension: "json")
    )

    private let coverage: MainlandCoverage?

    init(coverageURL: URL?) {
        coverage = coverageURL.flatMap { try? MainlandCoverage(contentsOf: $0) }
    }

    func usesAMapCoordinate(for coordinate: CLLocationCoordinate2D) -> Bool {
        coverage?.contains(coordinate) == true
    }

    // Convert raw route coordinates at the boundary with the map service.
    func coordinate(for coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard usesAMapCoordinate(for: coordinate) else { return coordinate }
        return Self.amapCoordinate(for: coordinate)
    }

    private static func amapCoordinate(for coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let east = coordinate.longitude - 105
        let north = coordinate.latitude - 35
        let radians = coordinate.latitude * .pi / 180
        let semiMajorAxis = 6_378_245.0
        let eccentricitySquared = 0.00669342162296594323
        let sine = sin(radians)
        let ellipsoidFactor = 1 - eccentricitySquared * sine * sine
        let primeVerticalRadius = semiMajorAxis / sqrt(ellipsoidFactor)
        let meridianRadius = primeVerticalRadius * (1 - eccentricitySquared) / ellipsoidFactor
        let latitudeOffset = northOffset(east: east, north: north) / meridianRadius * 180 / .pi
        let longitudeOffset = eastOffset(east: east, north: north) / (primeVerticalRadius * cos(radians)) * 180 / .pi
        return .init(latitude: coordinate.latitude + latitudeOffset, longitude: coordinate.longitude + longitudeOffset)
    }

    private static func northOffset(east: Double, north: Double) -> Double {
        let polynomial = -100 + 2 * east + 3 * north + 0.2 * north * north + 0.1 * east * north + 0.2 * sqrt(abs(east))
        let northWaves = 20 * sin(north * .pi) + 40 * sin(north * .pi / 3)
            + 160 * sin(north * .pi / 12) + 320 * sin(north * .pi / 30)
        return polynomial + (sharedWaves(east: east) + northWaves) * 2 / 3
    }

    private static func eastOffset(east: Double, north: Double) -> Double {
        let polynomial = 300 + east + 2 * north + 0.1 * east * east + 0.1 * east * north + 0.1 * sqrt(abs(east))
        let eastWaves = 20 * sin(east * .pi) + 40 * sin(east * .pi / 3)
            + 150 * sin(east * .pi / 12) + 300 * sin(east * .pi / 30)
        return polynomial + (sharedWaves(east: east) + eastWaves) * 2 / 3
    }

    private static func sharedWaves(east: Double) -> Double {
        20 * sin(6 * east * .pi) + 20 * sin(2 * east * .pi)
    }
}

private struct MainlandCoverage {
    private static let bandsPerDegree = 10.0

    private struct Edge {
        let south: Double
        let north: Double
        let longitudeAtSouth: Double
        let longitudePerDegree: Double
    }

    private let edgesByLatitude: [Int: [Edge]]
    private let longitudeRange: ClosedRange<Double>

    init(contentsOf url: URL) throws {
        let rings = try JSONDecoder().decode([[[Double]]].self, from: Data(contentsOf: url))
        var bands: [Int: [Edge]] = [:]
        var west = 180.0
        var east = -180.0
        for ring in rings {
            for (start, end) in zip(ring, ring.dropFirst()) {
                guard start.count == 2, end.count == 2,
                      (-180...180).contains(start[0]), (-180...180).contains(end[0]),
                      (-90...90).contains(start[1]), (-90...90).contains(end[1]) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                west = min(west, start[0], end[0])
                east = max(east, start[0], end[0])
                guard start[1] != end[1] else { continue }
                let south = start[1] < end[1] ? start : end
                let north = start[1] < end[1] ? end : start
                let edge = Edge(south: south[1], north: north[1], longitudeAtSouth: south[0],
                                longitudePerDegree: (north[0] - south[0]) / (north[1] - south[1]))
                let firstBand = Int(floor(edge.south * Self.bandsPerDegree))
                let lastBand = Int(floor(edge.north * Self.bandsPerDegree))
                for band in firstBand...lastBand {
                    bands[band, default: []].append(edge)
                }
            }
        }
        guard !bands.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        edgesByLatitude = bands
        longitudeRange = west...east
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        guard CLLocationCoordinate2DIsValid(coordinate),
              longitudeRange.contains(coordinate.longitude),
              let edges = edgesByLatitude[Int(floor(coordinate.latitude * Self.bandsPerDegree))] else { return false }
        // Count eastward crossings of the closed rings, using half-open edges at vertices.
        var inside = false
        for edge in edges where edge.south <= coordinate.latitude && coordinate.latitude < edge.north {
            let longitude = edge.longitudeAtSouth + (coordinate.latitude - edge.south) * edge.longitudePerDegree
            if coordinate.longitude < longitude {
                inside.toggle()
            }
        }
        return inside
    }
}

/// Fits the shortest longitude arc shared by interactive maps and snapshots.
struct RouteMapBounds {
    let region: MKCoordinateRegion

    init?(_ coordinates: [CLLocationCoordinate2D]) {
        let valid = coordinates.filter(CLLocationCoordinate2DIsValid)
        guard let south = valid.map(\.latitude).min(), let north = valid.map(\.latitude).max() else { return nil }
        let longitudes = valid.map(\.longitude).sorted()
        guard let first = longitudes.first, let last = longitudes.last else { return nil }
        var largestGap = first + 360 - last
        var west = first
        for (left, right) in zip(longitudes, longitudes.dropFirst()) where right - left > largestGap {
            largestGap = right - left
            west = right
        }
        let width = 360 - largestGap
        let longitude = (west + width / 2 + 540).truncatingRemainder(dividingBy: 360) - 180
        region = .init(center: .init(latitude: (north + south) / 2, longitude: longitude),
                       span: .init(latitudeDelta: north - south, longitudeDelta: width))
    }

    func point(for coordinate: CLLocationCoordinate2D) -> MKMapPoint {
        let p = MKMapPoint(coordinate)
        let reference = MKMapPoint(region.center)
        let world = MKMapRect.world.width
        let turns = ((reference.x - p.x) / world).rounded()
        return MKMapPoint(x: p.x + turns * world, y: p.y)
    }

    func snapshotRect(size: CGSize, padding: Double) -> MKMapRect {
        let center = region.center
        let span = region.span
        let width = span.longitudeDelta / 360 * MKMapRect.world.width
        let top = MKMapPoint(.init(latitude: center.latitude + span.latitudeDelta / 2, longitude: 0)).y
        let bottom = MKMapPoint(.init(latitude: center.latitude - span.latitudeDelta / 2, longitude: 0)).y
        let minimum = 300 * MKMapPointsPerMeterAtLatitude(center.latitude)
        let hasSize = size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
        let aspect = hasSize ? size.width / size.height : 1
        let height = max(bottom - top, width / aspect, minimum) * padding
        let fittedWidth = height * aspect
        let midX = MKMapPoint(center).x
        return .init(x: midX - fittedWidth / 2, y: (top + bottom - height) / 2, width: fittedWidth, height: height)
    }
}

// A HealthKit route belongs to one sample. Never connect independent samples or GPS gaps.
struct WorkoutRouteLines {
    private let projection: RouteMapProjection
    private(set) var lines: [[CLLocationCoordinate2D]] = []
    private var current: [CLLocationCoordinate2D] = []
    private var previous: Date?

    init(projection: RouteMapProjection = .standard) {
        self.projection = projection
    }

    mutating func append(_ point: CLLocation) {
        guard point.horizontalAccuracy >= 0, point.horizontalAccuracy <= LocationSampling.accuracyLimit,
              CLLocationCoordinate2DIsValid(point.coordinate) else { return }
        if let previous {
            let elapsed = point.timestamp.timeIntervalSince(previous)
            guard elapsed > 0 else { return }
            if elapsed > LocationSampling.maximumGap { finishSample() }
        }
        current.append(projection.coordinate(for: point.coordinate))
        previous = point.timestamp
    }

    mutating func finishSample() {
        if current.count > 1 { lines.append(current) }
        current = []
        previous = nil
    }
}
