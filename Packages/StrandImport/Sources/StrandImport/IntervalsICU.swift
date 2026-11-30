import Foundation

// intervals.icu connection — the PURE half (no networking, no Keychain, no UI). Request builders, JSON
// parsers, the wellness write-back body and the cached "training snapshot" the home screen draws from.
//
// API facts are from the official OpenAPI spec (intervals.icu/api/v1/docs):
//   • Auth: HTTP Basic, username "API_KEY", password = the athlete's personal key (Settings → Developer).
//   • Athlete id "0" = the athlete who owns the key.
//   • Activities that reached intervals.icu FROM STRAVA come back as stubs (Strava's API terms); only
//     activities synced directly (Wahoo, MyWhoosh, Garmin, upload…) carry analysis. We flag those.

// MARK: - Requests

public enum IcuRequests {
    public static let apiBase = URL(string: "https://intervals.icu/api/v1")!
    public static let selfAthlete = "0"

    public static func authorization(apiKey: String) -> String {
        let raw = "API_KEY:\(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))"
        return "Basic " + Data(raw.utf8).base64EncodedString()
    }

    /// Completed activities between two LOCAL dates (inclusive), newest first per the API.
    public static func activities(apiKey: String, oldest: String, newest: String, limit: Int = 60) -> URLRequest {
        get("athlete/\(selfAthlete)/activities", apiKey, [
            .init(name: "oldest", value: oldest),
            .init(name: "newest", value: newest),
            .init(name: "limit", value: String(limit)),
        ])
    }

    /// The auto-detected / user intervals of one activity.
    public static func intervals(apiKey: String, activityId: String) -> URLRequest {
        get("activity/\(activityId)/intervals", apiKey, [])
    }

    /// Wellness rows (fitness/fatigue/form + HRV/RHR/sleep) between two local dates.
    public static func wellness(apiKey: String, oldest: String, newest: String) -> URLRequest {
        get("athlete/\(selfAthlete)/wellness", apiKey, [
            .init(name: "oldest", value: oldest),
            .init(name: "newest", value: newest),
        ])
    }

    /// Planned workouts and races on the calendar between two local dates.
    public static func events(apiKey: String, oldest: String, newest: String) -> URLRequest {
        get("athlete/\(selfAthlete)/events", apiKey, [
            .init(name: "oldest", value: oldest),
            .init(name: "newest", value: newest),
            .init(name: "category", value: "WORKOUT,RACE_A,RACE_B,RACE_C"),
        ])
    }

    /// Create/update ONE day's wellness record. Only the non-nil fields are sent, so values the athlete
    /// (or another integration) set for other fields are left alone.
    public static func putWellness(apiKey: String, _ w: IcuWellnessUpdate) -> URLRequest {
        var r = URLRequest(url: apiBase.appendingPathComponent("athlete/\(selfAthlete)/wellness/\(w.date)"))
        r.httpMethod = "PUT"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(authorization(apiKey: apiKey), forHTTPHeaderField: "Authorization")
        r.httpBody = w.jsonBody()
        return r
    }

    private static func get(_ path: String, _ apiKey: String, _ items: [URLQueryItem]) -> URLRequest {
        var c = URLComponents(url: apiBase.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !items.isEmpty { c.queryItems = items }
        var r = URLRequest(url: c.url!)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(authorization(apiKey: apiKey), forHTTPHeaderField: "Authorization")
        return r
    }
}

public enum IcuError: Error, Equatable, LocalizedError {
    case noKey
    case unauthorized
    case http(Int, String)
    case network(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .noKey: return "Add your intervals.icu API key first."
        case .unauthorized: return "intervals.icu rejected the API key. Copy it again from intervals.icu → Settings → Developer Settings."
        case .http(let c, let m): return "intervals.icu returned HTTP \(c). \(m)"
        case .network(let m): return "Couldn't reach intervals.icu: \(m)"
        case .badResponse(let m): return "Unexpected response from intervals.icu: \(m)"
        }
    }
}

// MARK: - Models

/// One completed activity with intervals.icu's analysis. Every metric is optional: nil means
/// intervals.icu didn't compute it (no power meter, no HR, or a Strava-restricted stub).
public struct IcuActivity: Equatable, Codable, Sendable {
    public var id: String
    public var name: String
    public var type: String
    /// Local start as intervals.icu gives it, e.g. "2026-11-29T13:41:00" (no zone).
    public var startLocal: String
    public var source: String?
    public var movingS: Int?
    public var elapsedS: Int?
    public var distanceM: Double?
    public var elevationM: Double?
    public var avgHr: Int?
    public var maxHr: Int?
    public var avgCadence: Double?
    public var calories: Int?
    /// intervals.icu training load (TSS-like).
    public var load: Int?
    public var avgWatts: Int?
    /// Normalized (weighted) power.
    public var npWatts: Int?
    /// Intensity factor as a PERCENT (64 = IF 0.64).
    public var intensityPct: Double?
    public var ftp: Int?
    public var variabilityIndex: Double?
    public var efficiencyFactor: Double?
    /// Aerobic decoupling, percent.
    public var decouplingPct: Double?
    public var trimp: Double?
    /// Fitness (CTL) and fatigue (ATL) after this activity.
    public var ctl: Double?
    public var atl: Double?
    /// Seconds in each power zone (Z1…), when intervals.icu computed zones.
    public var powerZoneSecs: [Int]
    /// Seconds in each HR zone (Z1…).
    public var hrZoneSecs: [Int]

    /// The local day key "yyyy-MM-dd".
    public var day: String { String(startLocal.prefix(10)) }

    /// A Strava-sourced stub: intervals.icu may not pass its data on (Strava API terms).
    public var isStravaRestricted: Bool {
        source == "STRAVA" && movingS == nil && load == nil && avgWatts == nil
    }

    public var isRide: Bool { type.lowercased().contains("ride") }

    public var durationS: Int? { movingS ?? elapsedS }
}

public struct IcuInterval: Equatable, Codable, Sendable {
    /// "WORK" or "RECOVERY".
    public var type: String
    public var label: String?
    public var startTimeS: Int?
    public var movingS: Int?
    public var avgWatts: Int?
    public var npWatts: Int?
    public var avgHr: Int?
    public var maxHr: Int?
    public var intensityPct: Int?
    public var zone: Int?

    public var isWork: Bool { type == "WORK" }
}

/// One day of intervals.icu wellness. `form` = fitness − fatigue (intervals.icu's definition).
public struct IcuWellness: Equatable, Codable, Sendable {
    public var date: String
    public var ctl: Double?
    public var atl: Double?
    public var rampRate: Double?
    public var restingHR: Int?
    public var hrv: Double?
    public var sleepSecs: Int?
    public var sleepScore: Double?

    public var form: Double? {
        guard let c = ctl, let a = atl else { return nil }
        return c - a
    }
}

/// A planned workout or race on the intervals.icu calendar.
public struct IcuEvent: Equatable, Codable, Sendable {
    public var id: Int
    public var startLocal: String
    /// WORKOUT, RACE_A, RACE_B, RACE_C.
    public var category: String
    public var name: String
    public var type: String?
    public var movingS: Int?
    public var load: Int?
    public var description: String?

    public var day: String { String(startLocal.prefix(10)) }
    public var isRace: Bool { category.hasPrefix("RACE") }
}

/// What NOOP writes back to intervals.icu each morning from the strap: the same fields the WHOOP
/// integration fills, so intervals.icu's wellness history continues after the subscription ends.
public struct IcuWellnessUpdate: Equatable, Sendable {
    public var date: String
    public var restingHR: Int?
    public var hrv: Double?
    public var sleepSecs: Int?
    public var sleepScore: Double?
    /// Recovery 0–100 → intervals.icu "readiness".
    public var readiness: Double?

    public init(date: String, restingHR: Int? = nil, hrv: Double? = nil, sleepSecs: Int? = nil,
                sleepScore: Double? = nil, readiness: Double? = nil) {
        self.date = date
        self.restingHR = restingHR
        self.hrv = hrv
        self.sleepSecs = sleepSecs
        self.sleepScore = sleepScore
        self.readiness = readiness
    }

    public var isEmpty: Bool { restingHR == nil && hrv == nil && sleepSecs == nil && sleepScore == nil && readiness == nil }

    func jsonBody() -> Data {
        var o: [String: Any] = ["id": date]
        if let v = restingHR { o["restingHR"] = v }
        if let v = hrv { o["hrv"] = (v * 10).rounded() / 10 }
        if let v = sleepSecs { o["sleepSecs"] = v }
        if let v = sleepScore { o["sleepScore"] = v.rounded() }
        if let v = readiness { o["readiness"] = v.rounded() }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }
}

// MARK: - Parsing

public enum IcuParse {
    public static func activities(_ data: Data) throws -> [IcuActivity] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw IcuError.badResponse("activities list was not an array")
        }
        return arr.compactMap(activity)
    }

    static func activity(_ o: [String: Any]) -> IcuActivity? {
        guard let id = IcuJSON.string(o["id"]) else { return nil }
        let start = (o["start_date_local"] as? String) ?? (o["start_date"] as? String) ?? ""
        guard start.count >= 10 else { return nil }
        let zones: [Int] = (o["icu_zone_times"] as? [[String: Any]] ?? []).compactMap { IcuJSON.int($0["secs"]) }
        let hrZones: [Int] = (o["icu_hr_zone_times"] as? [Any] ?? []).compactMap { IcuJSON.int($0) }
        return IcuActivity(
            id: id,
            name: (o["name"] as? String) ?? (o["type"] as? String) ?? "Activity",
            type: (o["type"] as? String) ?? "Workout",
            startLocal: start,
            source: o["source"] as? String,
            movingS: IcuJSON.int(o["moving_time"]),
            elapsedS: IcuJSON.int(o["elapsed_time"]),
            distanceM: IcuJSON.positive(o["distance"]),
            elevationM: IcuJSON.double(o["total_elevation_gain"]),
            avgHr: IcuJSON.positiveInt(o["average_heartrate"]),
            maxHr: IcuJSON.positiveInt(o["max_heartrate"]),
            avgCadence: IcuJSON.positive(o["average_cadence"]),
            calories: IcuJSON.positiveInt(o["calories"]),
            load: IcuJSON.int(o["icu_training_load"]),
            avgWatts: IcuJSON.positiveInt(o["icu_average_watts"]),
            npWatts: IcuJSON.positiveInt(o["icu_weighted_avg_watts"]),
            intensityPct: IcuJSON.positive(o["icu_intensity"]).map { $0 <= 2 ? $0 * 100 : $0 },
            ftp: IcuJSON.positiveInt(o["icu_ftp"]),
            variabilityIndex: IcuJSON.positive(o["icu_variability_index"]),
            efficiencyFactor: IcuJSON.positive(o["icu_efficiency_factor"]),
            decouplingPct: IcuJSON.double(o["decoupling"]),
            trimp: IcuJSON.positive(o["trimp"]),
            ctl: IcuJSON.double(o["icu_ctl"]),
            atl: IcuJSON.double(o["icu_atl"]),
            powerZoneSecs: zones,
            hrZoneSecs: hrZones)
    }

    public static func intervals(_ data: Data) throws -> [IcuInterval] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IcuError.badResponse("intervals were not an object")
        }
        return (o["icu_intervals"] as? [[String: Any]] ?? []).map { i in
            IcuInterval(type: (i["type"] as? String) ?? "WORK",
                        label: (i["label"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        startTimeS: IcuJSON.int(i["start_time"]),
                        movingS: IcuJSON.int(i["moving_time"]) ?? IcuJSON.int(i["elapsed_time"]),
                        avgWatts: IcuJSON.positiveInt(i["average_watts"]),
                        npWatts: IcuJSON.positiveInt(i["weighted_average_watts"]),
                        avgHr: IcuJSON.positiveInt(i["average_heartrate"]),
                        maxHr: IcuJSON.positiveInt(i["max_heartrate"]),
                        intensityPct: IcuJSON.positiveInt(i["intensity"]),
                        zone: IcuJSON.int(i["zone"]))
        }
    }

    public static func wellness(_ data: Data) throws -> [IcuWellness] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw IcuError.badResponse("wellness was not an array")
        }
        return arr.compactMap { o in
            guard let date = o["id"] as? String, date.count >= 10 else { return nil }
            return IcuWellness(date: String(date.prefix(10)),
                               ctl: IcuJSON.double(o["ctl"]), atl: IcuJSON.double(o["atl"]),
                               rampRate: IcuJSON.double(o["rampRate"]),
                               restingHR: IcuJSON.positiveInt(o["restingHR"]),
                               hrv: IcuJSON.positive(o["hrv"]),
                               sleepSecs: IcuJSON.positiveInt(o["sleepSecs"]),
                               sleepScore: IcuJSON.positive(o["sleepScore"]))
        }.sorted { $0.date < $1.date }
    }

    public static func events(_ data: Data) throws -> [IcuEvent] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw IcuError.badResponse("events were not an array")
        }
        return arr.compactMap { o in
            guard let id = IcuJSON.int(o["id"]), let start = o["start_date_local"] as? String, start.count >= 10
            else { return nil }
            return IcuEvent(id: id, startLocal: start, category: (o["category"] as? String) ?? "WORKOUT",
                            name: (o["name"] as? String) ?? "Workout", type: o["type"] as? String,
                            movingS: IcuJSON.int(o["moving_time"]), load: IcuJSON.int(o["icu_training_load"]),
                            description: o["description"] as? String)
        }.sorted { $0.startLocal < $1.startLocal }
    }
}

// MARK: - Snapshot (what the home screen draws)

/// Everything the home screen needs from intervals.icu, fetched in one sync and cached on device so the
/// screen draws instantly and offline. Codable for a plain JSON cache.
public struct IcuSnapshot: Equatable, Codable, Sendable {
    public var fetchedAt: Date
    /// Most recent wellness day that has fitness numbers.
    public var fitness: IcuWellness?
    /// Fitness 6 weeks ago, for the trend arrow.
    public var fitness6wAgoCtl: Double?
    /// Monday-to-Sunday of the current week.
    public var weekDays: [String]
    public var weekPlanned: [IcuEvent]
    public var weekDone: [IcuActivity]
    /// Most recent completed activity with analysis (rides preferred), plus its intervals.
    public var lastRide: IcuActivity?
    public var lastRideIntervals: [IcuInterval]
    /// Next race on the calendar (up to a year out).
    public var nextRace: IcuEvent?
    /// Recent activities that came through Strava and could not be read.
    public var restrictedCount: Int

    public init(fetchedAt: Date, fitness: IcuWellness?, fitness6wAgoCtl: Double?, weekDays: [String],
                weekPlanned: [IcuEvent], weekDone: [IcuActivity], lastRide: IcuActivity?,
                lastRideIntervals: [IcuInterval], nextRace: IcuEvent?, restrictedCount: Int) {
        self.fetchedAt = fetchedAt
        self.fitness = fitness
        self.fitness6wAgoCtl = fitness6wAgoCtl
        self.weekDays = weekDays
        self.weekPlanned = weekPlanned
        self.weekDone = weekDone
        self.lastRide = lastRide
        self.lastRideIntervals = lastRideIntervals
        self.nextRace = nextRace
        self.restrictedCount = restrictedCount
    }

    /// Hours done vs planned this week.
    public var weekDoneHours: Double { Double(weekDone.compactMap(\.durationS).reduce(0, +)) / 3600 }
    public var weekPlannedHours: Double { Double(weekPlanned.filter { !$0.isRace }.compactMap(\.movingS).reduce(0, +)) / 3600 }

    /// Per-day summary for the 7-day strip.
    public struct DayCell: Equatable, Sendable {
        public var day: String
        public var plannedName: String?
        public var plannedMin: Int?
        public var doneMin: Int?
        public var isRace: Bool
    }

    public var weekCells: [DayCell] {
        weekDays.map { d in
            let planned = weekPlanned.filter { $0.day == d }
            let done = weekDone.filter { $0.day == d }
            let doneSecs = done.compactMap(\.durationS).reduce(0, +)
            let planSecs = planned.compactMap(\.movingS).reduce(0, +)
            return DayCell(day: d,
                           plannedName: planned.first?.name,
                           plannedMin: planSecs > 0 ? Int((Double(planSecs) / 60).rounded()) : nil,
                           doneMin: doneSecs > 0 ? Int((Double(doneSecs) / 60).rounded()) : nil,
                           isRace: planned.contains { $0.isRace })
        }
    }

    /// Assemble a snapshot from raw API results. `today` is the local "yyyy-MM-dd".
    public static func assemble(today: String, weekDays: [String], wellness: [IcuWellness],
                                activities: [IcuActivity], events: [IcuEvent],
                                lastRideIntervals: [IcuInterval], fetchedAt: Date) -> IcuSnapshot {
        let withFitness = wellness.filter { $0.ctl != nil && $0.date <= today }
        let latest = withFitness.last
        var sixWeeks: Double?
        if let latestDay = latest?.date, let d = IcuDates.day(latestDay),
           let target = Calendar.icuUTC.date(byAdding: .day, value: -42, to: d) {
            let key = IcuDates.key(target)
            sixWeeks = withFitness.last { $0.date <= key }?.ctl
        }
        let weekSet = Set(weekDays)
        let readable = activities.filter { !$0.isStravaRestricted }
        let last = readable.filter(\.isRide).max { $0.startLocal < $1.startLocal }
            ?? readable.max { $0.startLocal < $1.startLocal }
        return IcuSnapshot(
            fetchedAt: fetchedAt,
            fitness: latest,
            fitness6wAgoCtl: sixWeeks,
            weekDays: weekDays,
            weekPlanned: events.filter { weekSet.contains($0.day) },
            weekDone: readable.filter { weekSet.contains($0.day) },
            lastRide: last,
            lastRideIntervals: lastRideIntervals,
            nextRace: events.filter { $0.isRace && $0.day >= today }.min { $0.startLocal < $1.startLocal },
            restrictedCount: activities.filter(\.isStravaRestricted).count)
    }

    public func encoded() -> Data? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return try? e.encode(self)
    }

    public static func decode(_ data: Data?) -> IcuSnapshot? {
        guard let data else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return try? d.decode(IcuSnapshot.self, from: data)
    }
}

// MARK: - Dates

/// Local-calendar day keys. intervals.icu dates are the athlete's LOCAL dates, so these helpers do
/// pure calendar arithmetic on "yyyy-MM-dd" strings (anchored at UTC to avoid DST edge effects).
public enum IcuDates {
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public static func key(_ d: Date) -> String { fmt.string(from: d) }
    public static func day(_ s: String) -> Date? { fmt.date(from: String(s.prefix(10))) }

    /// Today's key in the device's local time zone.
    public static func localToday(_ now: Date = Date(), tz: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: now)
    }

    public static func adding(_ days: Int, to key: String) -> String? {
        guard let d = day(key), let n = Calendar.icuUTC.date(byAdding: .day, value: days, to: d) else { return nil }
        return self.key(n)
    }

    /// Monday…Sunday containing `key` (training weeks start Monday, as on intervals.icu).
    public static func week(containing key: String) -> [String] {
        guard let d = day(key) else { return [] }
        let weekday = Calendar.icuUTC.component(.weekday, from: d)   // 1 = Sunday
        let back = (weekday + 5) % 7                                  // days since Monday
        guard let monday = Calendar.icuUTC.date(byAdding: .day, value: -back, to: d) else { return [] }
        return (0..<7).compactMap { Calendar.icuUTC.date(byAdding: .day, value: $0, to: monday) }.map(self.key)
    }

    /// "Mon", "Tue"… for a key.
    public static func shortWeekday(_ key: String) -> String {
        guard let d = day(key) else { return "" }
        return ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][Calendar.icuUTC.component(.weekday, from: d) - 1]
    }

    /// Whole days from `from` to `to` (both keys).
    public static func daysBetween(_ from: String, _ to: String) -> Int? {
        guard let a = day(from), let b = day(to) else { return nil }
        return Calendar.icuUTC.dateComponents([.day], from: a, to: b).day
    }
}

extension Calendar {
    static let icuUTC: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
}

enum IcuJSON {
    static func string(_ v: Any?) -> String? {
        if let s = v as? String, !s.isEmpty { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
    static func int(_ v: Any?) -> Int? {
        if v is NSNull { return nil }
        if let i = v as? Int { return i }
        if let d = v as? Double, d.isFinite { return Int(d.rounded()) }
        if let n = v as? NSNumber { return n.intValue }
        return nil
    }
    static func double(_ v: Any?) -> Double? {
        if v is NSNull { return nil }
        if let d = v as? Double, d.isFinite { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        return nil
    }
    static func positive(_ v: Any?) -> Double? { double(v).flatMap { $0 > 0 ? $0 : nil } }
    static func positiveInt(_ v: Any?) -> Int? { int(v).flatMap { $0 > 0 ? $0 : nil } }
}
