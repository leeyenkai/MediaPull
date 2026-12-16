import Foundation
import MediaPullCore

/// Place names from a bundled GeoNames table, without any network access (R-3605, D-59).
/// The table is `places.tsv`: name, region, country, latitude, longitude, population, one place per line.
public final class OfflineGeocoder: Sendable {
    struct Place: Sendable {
        var lat: Float
        var lon: Float
        var population: Int32
        var name: String
        var region: String
        var country: String
    }

    let places: [Place]
    /// Place indexes by whole-degree cell.
    let cells: [Int: [Int32]]
    public static let maximumDistance = 50.0

    public init?(table url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var places: [Place] = []
        places.reserveCapacity(200_000)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count >= 6, let lat = Float(f[3]), let lon = Float(f[4]) else { continue }
            places.append(Place(
                lat: lat,
                lon: lon,
                population: Int32(f[5]) ?? 0,
                name: String(f[0]),
                region: String(f[1]),
                country: String(f[2])
            ))
        }
        guard !places.isEmpty else { return nil }
        var cells: [Int: [Int32]] = [:]
        for (i, p) in places.enumerated() {
            cells[Self.cell(Double(p.lat), Double(p.lon)), default: []].append(Int32(i))
        }
        self.places = places
        self.cells = cells
    }

    static func cell(_ lat: Double, _ lon: Double) -> Int {
        let la = Int(floor(lat)) + 90, lo = (Int(floor(lon)) + 180 + 360) % 360
        return la * 360 + lo
    }

    static func distanceKm(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let r = 6371.0, p = Double.pi / 180
        let a = sin((lat2 - lat1) * p / 2), b = sin((lon2 - lon1) * p / 2)
        let h = a * a + cos(lat1 * p) * cos(lat2 * p) * b * b
        return 2 * r * asin(min(1, sqrt(h)))
    }

    /// The nearest place within 50 km (R-3605). The table also lists parts of cities (Paris 16 Passy, Kabukicho), so a place
    /// in the same region with ten times the nearest's people or more is named instead when the nearest lies within its
    /// reach, about where those people live (√population / 250 km, 5.8 km for Paris): a photo at the Eiffel Tower is in
    /// Paris. Nothing else leans to larger places (audit 2026-12-16-13, E13-3).
    public func place(latitude: Double, longitude: Double) -> PlaceName? {
        guard (-90 ... 90).contains(latitude), (-180 ... 180).contains(longitude) else { return nil }
        let latSpan = 1
        let lonSpan = Int(ceil(0.5 / max(0.05, cos(latitude * .pi / 180)))) + 1
        var nearest: (distance: Double, index: Int)?
        var nearby: [Int] = []
        for dLat in -latSpan ... latSpan {
            for dLon in -lonSpan ... lonSpan {
                guard let list = cells[Self.cell(latitude + Double(dLat), longitude + Double(dLon))] else { continue }
                for i in list {
                    let p = places[Int(i)]
                    let d = Self.distanceKm(latitude, longitude, Double(p.lat), Double(p.lon))
                    guard d <= Self.maximumDistance else { continue }
                    nearby.append(Int(i))
                    if nearest == nil || d < nearest!.distance {
                        nearest = (d, Int(i))
                    }
                }
            }
        }
        guard let nearest else { return nil }
        let first = places[nearest.index]
        var chosen = first
        // A larger place of the nearest's region is named instead when its reach covers the photo itself (a city centre
        // with many listed parts, E21-E1), or covers a nearest place it is ten times larger than (a part of the city).
        for index in nearby {
            let p = places[index]
            guard p.population > chosen.population, p.region == first.region, p.country == first.country else { continue }
            let reach = Double(p.population).squareRoot() / 250
            let coversPhoto = Self.distanceKm(latitude, longitude, Double(p.lat), Double(p.lon)) <= reach
            let coversPart = Int64(p.population) >= 10 * Int64(max(first.population, 1))
                && Self.distanceKm(Double(first.lat), Double(first.lon), Double(p.lat), Double(p.lon)) <= reach
            if coversPhoto || coversPart { chosen = p }
        }
        return PlaceName(city: chosen.name, region: chosen.region.isEmpty ? nil : chosen.region, country: chosen.country)
    }

    /// Places whose name starts with `text` (any case or accent), largest first: to set a photo's location without a map
    /// or any online search (R-4508, D-59).
    public func search(_ text: String, limit: Int = 8) -> [(place: PlaceName, latitude: Double, longitude: Double)] {
        let wanted = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespaces)
        guard wanted.count >= 2 else { return [] }
        var found: [Place] = []
        for place in places where place.name.count >= wanted.count {
            if place.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(wanted) {
                found.append(place)
            }
        }
        return found.sorted { $0.population > $1.population }.prefix(limit).map {
            (PlaceName(city: $0.name, region: $0.region.isEmpty ? nil : $0.region, country: $0.country), Double($0.lat), Double($0.lon))
        }
    }

    public var count: Int {
        places.count
    }
}
