import Foundation

/// Where files were taken, gathered into pins for the map (R-4402): one per cell of a grid over the area shown, so a
/// zoomed-out map never draws thousands of pins. Pure, so it is tested without a map.
public enum MapClusters {
    public struct Point: Sendable, Hashable {
        public var id: String
        public var latitude: Double
        public var longitude: Double

        public init(id: String, latitude: Double, longitude: Double) {
            self.id = id
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    public struct Cluster: Sendable, Hashable, Identifiable {
        public var latitude: Double
        public var longitude: Double
        public var ids: [String]
        public var id: String { ids.first ?? "\(latitude),\(longitude)" }
    }

    /// An area on the map: its south-west and north-east corners. Edges are kept within -180...180, so an area across the
    /// date line has its west edge east of its east edge; one 360 degrees wide or more is the whole width of the world.
    public struct Area: Sendable, Equatable {
        public var south: Double
        public var west: Double
        public var north: Double
        public var east: Double

        /// `west` and `east` as the map gives them, which may run past 180 (a region centred near the date line).
        public init(south: Double, west: Double, north: Double, east: Double) {
            self.south = min(south, north)
            self.north = max(south, north)
            if east - west >= 360 {
                self.west = -180
                self.east = 180
            } else {
                self.west = MapClusters.wrapped(west)
                self.east = MapClusters.wrapped(east)
            }
        }

        /// The area drawn on the map between two points: the one further left on screen is the west edge, since across the
        /// date line the smaller longitude is the east one (audit 2026-12-14-2).
        public static func drawn(_ a: (x: Double, latitude: Double, longitude: Double),
                                 _ b: (x: Double, latitude: Double, longitude: Double)) -> Area
        {
            let (left, right) = a.x <= b.x ? (a, b) : (b, a)
            return Area(south: min(a.latitude, b.latitude), west: left.longitude, north: max(a.latitude, b.latitude),
                        east: right.longitude)
        }

        /// Crossing the date line (west east of east) is handled.
        public func contains(latitude: Double, longitude: Double) -> Bool {
            guard latitude >= south, latitude <= north else { return false }
            let longitude = MapClusters.wrapped(longitude)
            return west <= east ? longitude >= west && longitude <= east : longitude >= west || longitude <= east
        }

        /// Degrees east of the west edge, 0..<360.
        func offset(_ longitude: Double) -> Double {
            let x = (longitude - west).truncatingRemainder(dividingBy: 360)
            return x < 0 ? x + 360 : x
        }
    }

    /// A longitude within -180...180.
    public static func wrapped(_ longitude: Double) -> Double {
        guard longitude.isFinite, abs(longitude) > 180 else { return longitude }
        return remainder(longitude, 360)
    }

    /// Points inside `area`, joined per grid cell (`cells` across the area's width), at most `limit` pins: the grid
    /// coarsens until they fit. Each pin sits at its points' average.
    public static func clusters(_ points: [Point], in area: Area, cells: Int = 24, limit: Int = 500) -> [Cluster] {
        let inside = points.filter { area.contains(latitude: $0.latitude, longitude: $0.longitude) }
        var cells = max(cells, 1)
        while true {
            let width = (area.east >= area.west ? area.east - area.west : area.east + 360 - area.west) / Double(cells)
            let height = max(area.north - area.south, 1e-9) / Double(cells)
            var buckets: [Int: [Point]] = [:]
            for point in inside {
                let column = min(Int(area.offset(point.longitude) / max(width, 1e-9)), cells - 1)
                let row = min(Int((point.latitude - area.south) / height), cells - 1)
                buckets[row * cells + column, default: []].append(point)
            }
            if buckets.count <= limit || cells == 1 {
                return buckets.keys.sorted().map { key in
                    let members = buckets[key] ?? []
                    let lat = members.map(\.latitude).reduce(0, +) / Double(members.count)
                    // Averaged east of the west edge, so a pin of points on both sides of the date line stays between them.
                    let x = members.map { area.offset($0.longitude) }.reduce(0, +) / Double(members.count)
                    return Cluster(latitude: lat, longitude: wrapped(area.west + x), ids: members.map(\.id).sorted())
                }
            }
            cells = max(cells / 2, 1)
        }
    }
}

/// Files counted per day, month or year for the timeline strip (R-4403).
public enum Timeline {
    public enum Scale: String, Sendable, CaseIterable {
        case day, month, year

        public var label: String {
            switch self {
            case .day: "Days"
            case .month: "Months"
            case .year: "Years"
            }
        }

        var component: Calendar.Component {
            switch self {
            case .day: .day
            case .month: .month
            case .year: .year
            }
        }
    }

    public struct Bucket: Sendable, Hashable, Identifiable {
        public var start: Date
        public var end: Date
        public var ids: [String]
        public var id: Date { start }
    }

    /// The scale that keeps the strip readable for this span: days up to two months, months up to six years, else years.
    public static func scale(from first: Date, to last: Date) -> Scale {
        let days = last.timeIntervalSince(first) / 86400
        return days <= 62 ? .day : days <= 6 * 366 ? .month : .year
    }

    /// The buckets a drag across a strip of `width` points covers, from `start` to `end` (either order, inside or outside the
    /// strip); nil for an empty strip. Never an empty or reversed range, however many buckets share a point (audit
    /// 2026-12-14-2, C-1).
    public static func buckets(between start: Double, and end: Double, width: Double, count: Int) -> ClosedRange<Int>? {
        guard count > 0, width > 0, start.isFinite, end.isFinite else { return nil }
        func index(_ x: Double) -> Int {
            let clamped = min(max(x, 0), width)
            return min(Int(clamped / width * Double(count)), count - 1)
        }
        let (a, b) = (index(start), index(end))
        return min(a, b) ... max(a, b)
    }

    /// The most bars a strip holds at the day and month scales; past it the strip is drawn one scale coarser.
    public static let maxBars = 5000
    /// Years are cut only past this many, which only a date beyond belief needs (every year from 1 to 9999 fits).
    static let maxYears = 10000

    /// The strip for `wanted`: one bucket per day, month or year from the first file's to the last's, empty ones included,
    /// so gaps show. When `wanted` needs more than `maxBars` bars, the next coarser scale is used instead, so the strip
    /// always reaches the last file (audit 2026-12-16-19, E19-1).
    public static func strip(_ dated: [(id: String, date: Date)], wanted: Scale, calendar: Calendar = .current)
        -> (scale: Scale, buckets: [Bucket])
    {
        for scale in Scale.allCases.drop(while: { $0 != wanted }) where scale != .year {
            if let buckets = buckets(dated, scale: scale, calendar: calendar, limit: maxBars) { return (scale, buckets) }
        }
        return (.year, buckets(dated, scale: .year, calendar: calendar, limit: nil) ?? [])
    }

    /// One bucket per day, month or year from the first file's to the last's, empty ones included, so gaps show; at a
    /// scale that needs too many bars, the next coarser one (`strip`).
    public static func buckets(_ dated: [(id: String, date: Date)], scale: Scale, calendar: Calendar = .current) -> [Bucket] {
        strip(dated, wanted: scale, calendar: calendar).buckets
    }

    /// nil when the strip would need more than `limit` bars; without a limit, at most `maxYears` bars.
    static func buckets(_ dated: [(id: String, date: Date)], scale: Scale, calendar: Calendar, limit: Int?) -> [Bucket]? {
        guard let first = dated.map(\.date).min(), let last = dated.map(\.date).max(),
              var start = calendar.dateInterval(of: scale.component, for: first)?.start
        else { return [] }
        var byStart: [Date: [String]] = [:]
        for item in dated {
            guard let bucket = calendar.dateInterval(of: scale.component, for: item.date)?.start else { continue }
            byStart[bucket, default: []].append(item.id)
        }
        var out: [Bucket] = []
        while start <= last, out.count < maxYears {
            if let limit, out.count >= limit { return nil }
            // The bucket's own end, so a day that starts at 01:00 (summer time starting at midnight) does not shift every
            // later bucket off its day (audit 2026-12-15-8, E8-2).
            guard let end = calendar.dateInterval(of: scale.component, for: start)?.end, end > start else { break }
            out.append(Bucket(start: start, end: end, ids: byStart[start] ?? []))
            start = end
        }
        return out
    }
}
