import Foundation

// Strava two-way sync — the PURE half (no networking, no Keychain, no UI). URL/request builders, JSON
// parsers and the TCX writer used for uploads all live here so they unit-test without an app. The app
// layer (Strand/Strava/) owns OAuth presentation, token storage, URLSession and persistence.
//
// Strava API reference: https://developers.strava.com/docs/reference/
// The user brings their OWN Strava API app (Client ID + Secret from strava.com/settings/api), entered in
// the app and kept in the Keychain — nothing is baked into the binary or the repo.

// MARK: - Credentials & tokens

/// The user's own Strava API application.
public struct StravaAppCredentials: Equatable, Codable, Sendable {
    public var clientId: String
    public var clientSecret: String
    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Both halves present. Strava client ids are numeric; we don't over-validate beyond non-blank.
    public var isComplete: Bool { !clientId.isEmpty && !clientSecret.isEmpty }
}

/// OAuth tokens. Strava returns an absolute `expires_at` (unix seconds) and ROTATES the refresh token on
/// every refresh, so the whole struct must be re-saved after each refresh.
public struct StravaTokens: Equatable, Codable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Int
    public var athleteName: String?
    /// Scopes the user actually granted (they can untick boxes on the consent page).
    public var scope: String?

    public init(accessToken: String, refreshToken: String, expiresAt: Int,
                athleteName: String? = nil, scope: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.athleteName = athleteName
        self.scope = scope
    }

    /// Refresh a little early (5 min skew) so a token never expires mid-request.
    public func isExpired(now: Date = Date()) -> Bool {
        Int(now.timeIntervalSince1970) >= expiresAt - 300
    }

    public var canUpload: Bool { scope?.contains("activity:write") ?? false }
}

public enum StravaError: Error, Equatable, LocalizedError {
    case notConfigured
    case notConnected
    case authFailed(String)
    case tokenExchangeFailed(String)
    case http(Int, String)
    case rateLimited
    case network(String)
    case badResponse(String)
    case uploadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "Add your Strava Client ID and Client Secret first."
        case .notConnected: return "Not connected to Strava."
        case .authFailed(let m): return "Strava sign-in failed: \(m)"
        case .tokenExchangeFailed(let m): return "Strava token exchange failed: \(m)"
        case .http(let c, let m): return "Strava returned HTTP \(c). \(m)"
        case .rateLimited: return "Strava rate limit reached. Try again in 15 minutes."
        case .network(let m): return "Network error talking to Strava: \(m)"
        case .badResponse(let m): return "Unexpected response from Strava: \(m)"
        case .uploadFailed(let m): return "Strava upload failed: \(m)"
        }
    }
}

// MARK: - OAuth

public enum StravaOAuth {
    public static let authorizeEndpoint = URL(string: "https://www.strava.com/oauth/authorize")!
    public static let tokenEndpoint = URL(string: "https://www.strava.com/oauth/token")!
    /// Redirect for the in-app web sign-in. Strava checks the redirect HOST against the app's
    /// "Authorization Callback Domain", so the user sets that field to `localhost`.
    public static let redirectURI = "noop://localhost/strava"
    public static let callbackScheme = "noop"
    /// Minimum scopes: read all activities (incl. private) to import, write to upload NOOP workouts.
    public static let scope = "read,activity:read_all,activity:write"

    public static func authorizeURL(clientId: String, state: String) -> URL {
        var c = URLComponents(url: authorizeEndpoint, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "approval_prompt", value: "auto"),
            .init(name: "scope", value: scope),
            .init(name: "state", value: state),
        ]
        return c.url!
    }

    /// Result of parsing the redirect back from Strava.
    public struct Callback: Equatable, Sendable {
        public var code: String
        public var grantedScope: String?
    }

    /// Validate `state` and pull the code (+ granted scope) out of the redirect URL.
    public static func parseCallback(_ url: URL, expectedState: String) throws -> Callback {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var q: [String: String] = [:]
        for i in items { q[i.name] = i.value ?? "" }
        if let err = q["error"], !err.isEmpty { throw StravaError.authFailed(err) }
        guard q["state"] == expectedState else { throw StravaError.authFailed("state mismatch") }
        guard let code = q["code"], !code.isEmpty else { throw StravaError.authFailed("no code returned") }
        return Callback(code: code, grantedScope: q["scope"])
    }

    public static func tokenExchangeRequest(_ creds: StravaAppCredentials, code: String) -> URLRequest {
        StravaHTTP.form(tokenEndpoint, [
            "client_id": creds.clientId,
            "client_secret": creds.clientSecret,
            "code": code,
            "grant_type": "authorization_code",
        ])
    }

    public static func refreshRequest(_ creds: StravaAppCredentials, refreshToken: String) -> URLRequest {
        StravaHTTP.form(tokenEndpoint, [
            "client_id": creds.clientId,
            "client_secret": creds.clientSecret,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token",
        ])
    }

    /// Parse a token response. A refresh response has no `athlete`; the caller carries name/scope over.
    public static func parseTokenResponse(_ data: Data, grantedScope: String? = nil) throws -> StravaTokens {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty,
              let refresh = obj["refresh_token"] as? String, !refresh.isEmpty,
              let expiresAt = StravaJSON.int(obj["expires_at"]) else {
            throw StravaError.tokenExchangeFailed(String(data: data, encoding: .utf8) ?? "")
        }
        var name: String?
        if let athlete = obj["athlete"] as? [String: Any] {
            let parts = [athlete["firstname"] as? String, athlete["lastname"] as? String]
                .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !parts.isEmpty { name = parts.joined(separator: " ") }
        }
        return StravaTokens(accessToken: access, refreshToken: refresh, expiresAt: expiresAt,
                            athleteName: name, scope: grantedScope)
    }
}

// MARK: - API requests

public enum StravaRequests {
    public static let apiBase = URL(string: "https://www.strava.com/api/v3")!

    /// One page of the athlete's activities started after `after` (unix seconds), oldest first.
    public static func listActivities(token: String, after: Int, page: Int, perPage: Int = 100) -> URLRequest {
        var c = URLComponents(url: apiBase.appendingPathComponent("athlete/activities"),
                              resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "after", value: String(after)),
            .init(name: "page", value: String(page)),
            .init(name: "per_page", value: String(perPage)),
        ]
        return authed(URLRequest(url: c.url!), token)
    }

    /// Time, heart-rate and lat/lng streams for one activity, keyed by type.
    public static func streams(token: String, activityId: Int64) -> URLRequest {
        var c = URLComponents(url: apiBase.appendingPathComponent("activities/\(activityId)/streams"),
                              resolvingAgainstBaseURL: false)!
        c.queryItems = [
            .init(name: "keys", value: "time,heartrate,latlng"),
            .init(name: "key_by_type", value: "true"),
        ]
        return authed(URLRequest(url: c.url!), token)
    }

    /// Multipart upload of a TCX file. `externalId` lets Strava reject a re-upload of the same workout.
    public static func upload(token: String, tcx: Data, name: String, externalId: String,
                              description: String?, boundary: String = "noop-\(UUID().uuidString)") -> URLRequest {
        var req = URLRequest(url: apiBase.appendingPathComponent("uploads"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func field(_ k: String, _ v: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        field("data_type", "tcx")
        field("name", name)
        field("external_id", externalId)
        if let description, !description.isEmpty { field("description", description) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(externalId).tcx\"\r\nContent-Type: application/vnd.garmin.tcx+xml\r\n\r\n".utf8))
        body.append(tcx)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        req.httpBody = body
        return authed(req, token)
    }

    public static func uploadStatus(token: String, uploadId: Int64) -> URLRequest {
        authed(URLRequest(url: apiBase.appendingPathComponent("uploads/\(uploadId)")), token)
    }

    private static func authed(_ r: URLRequest, _ token: String) -> URLRequest {
        var r = r
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }
}

// MARK: - Parsed models

/// One activity from `GET /athlete/activities` (summary representation).
public struct StravaActivity: Equatable, Sendable {
    public var id: Int64
    public var name: String
    /// `sport_type` (preferred, finer-grained) else legacy `type`, e.g. "Run", "Ride", "VirtualRide".
    public var sportType: String
    public var start: Date
    public var elapsedS: Int
    public var movingS: Int?
    public var distanceM: Double?
    public var avgHr: Int?
    public var maxHr: Int?
    public var kilojoules: Double?
    public var hasHeartrate: Bool
    public var externalId: String?
    public var hasMap: Bool

    public var end: Date { start.addingTimeInterval(TimeInterval(max(elapsedS, 0))) }

    /// True when this activity is one NOOP itself uploaded (so a pull never re-imports our own push).
    public var isFromNoop: Bool { externalId?.hasPrefix(StravaSync.externalIdPrefix) ?? false }

    /// NOOP's sport label (same table the file importer uses so Strava + file imports agree).
    public var noopSport: String { StravaSync.noopSport(fromStrava: sportType) }

    /// Energy estimate: Strava summary gives `kilojoules` (mechanical work, rides with power). The common
    /// 1 kJ ≈ 1 kcal rule of thumb (≈ 24% gross efficiency) — nil when Strava gave nothing.
    public var energyKcal: Double? { kilojoules.flatMap { $0 > 0 ? $0 : nil } }
}

/// Streams for one activity, already converted to absolute time.
public struct StravaStreams: Equatable, Sendable {
    public var hr: [ActivityHRSample]
    public var route: [RoutePoint]
    public init(hr: [ActivityHRSample] = [], route: [RoutePoint] = []) {
        self.hr = hr
        self.route = route
    }
}

public enum StravaParse {
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func activities(_ data: Data) throws -> [StravaActivity] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw StravaError.badResponse("activities list was not an array")
        }
        return arr.compactMap(activity)
    }

    static func activity(_ o: [String: Any]) -> StravaActivity? {
        guard let id = StravaJSON.int64(o["id"]),
              let startStr = o["start_date"] as? String,
              let start = isoFormatter.date(from: startStr),
              let elapsed = StravaJSON.int(o["elapsed_time"]) else { return nil }
        let sport = (o["sport_type"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (o["type"] as? String) ?? "Workout"
        let map = o["map"] as? [String: Any]
        let poly = map?["summary_polyline"] as? String
        return StravaActivity(
            id: id,
            name: (o["name"] as? String) ?? sport,
            sportType: sport,
            start: start,
            elapsedS: elapsed,
            movingS: StravaJSON.int(o["moving_time"]),
            distanceM: StravaJSON.double(o["distance"]).flatMap { $0 > 0 ? $0 : nil },
            avgHr: StravaJSON.double(o["average_heartrate"]).map { Int($0.rounded()) },
            maxHr: StravaJSON.double(o["max_heartrate"]).map { Int($0.rounded()) },
            kilojoules: StravaJSON.double(o["kilojoules"]),
            hasHeartrate: (o["has_heartrate"] as? Bool) ?? false,
            externalId: o["external_id"] as? String,
            hasMap: !(poly ?? "").isEmpty)
    }

    /// Parse `key_by_type=true` streams. `time` is seconds from activity start; samples are aligned by index.
    public static func streams(_ data: Data, start: Date) throws -> StravaStreams {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StravaError.badResponse("streams were not an object")
        }
        func series(_ key: String) -> [Any] {
            ((obj[key] as? [String: Any])?["data"] as? [Any]) ?? []
        }
        let time = series("time").compactMap { StravaJSON.int($0) }
        let t0 = Int(start.timeIntervalSince1970)
        var hr: [ActivityHRSample] = []
        let hrData = series("heartrate")
        for (i, v) in hrData.enumerated() where i < time.count {
            guard let bpm = StravaJSON.int(v), (25...250).contains(bpm) else { continue }
            hr.append(ActivityHRSample(ts: t0 + time[i], bpm: bpm))
        }
        var route: [RoutePoint] = []
        for v in series("latlng") {
            guard let pair = v as? [Any], pair.count == 2,
                  let lat = StravaJSON.double(pair[0]), let lon = StravaJSON.double(pair[1]),
                  (-90...90).contains(lat), (-180...180).contains(lon) else { continue }
            route.append(RoutePoint(lat: lat, lon: lon))
        }
        return StravaStreams(hr: hr, route: route)
    }

    /// Outcome of an upload status poll.
    public enum UploadState: Equatable, Sendable {
        case processing(uploadId: Int64)
        case done(activityId: Int64)
        /// Strava already has this activity (e.g. same file uploaded before) — treat as success.
        case duplicate(activityId: Int64?)
        case failed(String)
    }

    public static func uploadState(_ data: Data) throws -> UploadState {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StravaError.badResponse("upload status was not an object")
        }
        if let aid = StravaJSON.int64(o["activity_id"]) { return .done(activityId: aid) }
        if let err = o["error"] as? String, !err.isEmpty {
            if err.lowercased().contains("duplicate") {
                // "... duplicate of <a href='/activities/123'>..." — recover the id when present.
                let digits = err.components(separatedBy: "/activities/").dropFirst().first?
                    .prefix { $0.isNumber }
                return .duplicate(activityId: digits.flatMap { Int64($0) })
            }
            return .failed(err)
        }
        guard let uid = StravaJSON.int64(o["id"]) else { throw StravaError.badResponse("upload had no id") }
        return .processing(uploadId: uid)
    }
}

// MARK: - Sync rules

public enum StravaSync {
    /// Every NOOP upload's `external_id` starts with this so pulls can skip our own activities.
    public static let externalIdPrefix = "noop-"
    /// Notes prefix on rows pulled FROM Strava, so a push never sends them back.
    public static let importNotePrefix = "Strava"
    /// First sync looks back this far.
    public static let initialLookbackDays = 30

    public static func externalId(startTs: Int, sport: String) -> String {
        let slug = sport.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return "\(externalIdPrefix)\(startTs)-\(String(slug))"
    }

    /// Strava `sport_type` → NOOP sport label. Falls back to the file importer's table, then to a
    /// "TrailRun" → "Trail Run" de-camel so unknown types still read nicely.
    public static func noopSport(fromStrava raw: String) -> String {
        switch raw {
        case "Run", "TrailRun", "VirtualRun": return "Running"
        case "Ride", "VirtualRide", "GravelRide", "MountainBikeRide", "EBikeRide", "EMountainBikeRide": return "Cycling"
        case "Swim": return "Swimming"
        case "Walk": return "Walking"
        case "Hike": return "Hiking"
        case "WeightTraining": return "Strength Training"
        case "Rowing", "VirtualRow": return "Rowing"
        case "Workout": return "Activity"
        default:
            var out = ""
            for ch in raw {
                if ch.isUppercase, !out.isEmpty { out.append(" ") }
                out.append(ch)
            }
            return out.isEmpty ? "Activity" : out
        }
    }

    /// NOOP sport → TCX `Sport` attribute (TCX only knows Running / Biking / Other; Strava then infers).
    public static func tcxSport(forNoop sport: String) -> String {
        let s = sport.lowercased()
        if s.contains("run") || s.contains("jog") { return "Running" }
        if s.contains("cycl") || s.contains("bik") || s.contains("ride") || s.contains("spin") { return "Biking" }
        return "Other"
    }

    /// The one-line note stored on an imported row (also the push-loop guard via its prefix).
    public static func importNote(_ a: StravaActivity, hrSamples: Int, gpsPoints: Int) -> String {
        var parts = ["\(importNotePrefix) · \(a.name)"]
        if hrSamples > 0 { parts.append("\(hrSamples) HR samples") }
        if gpsPoints > 0 { parts.append("\(gpsPoints) GPS points") }
        parts.append("strava.com/activities/\(a.id)")
        return parts.joined(separator: " · ")
    }

    /// True for a workout row that came from Strava (never push it back).
    public static func isStravaImport(notes: String?) -> Bool {
        notes?.hasPrefix(importNotePrefix + " · ") ?? false
    }

    /// Map a Strava activity (+ optional streams) onto the importer's `ActivityFile` shape so it can be
    /// stored exactly like an imported GPX/TCX/FIT file (same source id, same Effort/day-owner rules).
    public static func activityFile(_ a: StravaActivity, streams: StravaStreams?) -> ActivityFile {
        let hr = streams?.hr ?? []
        let route = streams?.route ?? []
        var avg = a.avgHr, mx = a.maxHr
        if !hr.isEmpty {
            if avg == nil { avg = Int((Double(hr.map(\.bpm).reduce(0, +)) / Double(hr.count)).rounded()) }
            if mx == nil { mx = hr.map(\.bpm).max() }
        }
        return ActivityFile(kind: .tcx, start: a.start, end: a.end, sport: a.noopSport,
                            distanceM: a.distanceM, energyKcal: a.energyKcal, steps: nil,
                            avgHr: avg, maxHr: mx, ascentM: nil,
                            gpsPointCount: route.count, hrSampleCount: hr.count,
                            route: route, hrSamples: hr)
    }
}

// MARK: - TCX writer (uploads)

/// Builds a Garmin TCX file from a NOOP workout: the strap's measured HR samples as trackpoints, plus a
/// recorded GPS route when there is one (route points get times interpolated across the session, the same
/// honest limit `RouteExporter` documents, then HR is attached by nearest time).
public enum StravaTCX {
    public static func build(startTs: Int, endTs: Int, sport: String,
                             hr: [ActivityHRSample], route: [RoutePoint],
                             distanceM: Double?, energyKcal: Double?, avgHr: Int?, maxHr: Int?) -> Data {
        let total = max(endTs - startTs, 1)
        let hrSorted = hr.filter { $0.ts >= startTs && $0.ts <= endTs }.sorted { $0.ts < $1.ts }

        // Trackpoints: route-driven if there is a route, else one per HR sample (thinned to ≥1 s apart).
        struct TP { var ts: Int; var bpm: Int?; var pos: RoutePoint? }
        var points: [TP] = []
        if route.count >= 2 {
            let n = route.count
            for (i, p) in route.enumerated() {
                let ts = startTs + Int((Double(i) / Double(n - 1) * Double(total)).rounded())
                points.append(TP(ts: ts, bpm: nearestBpm(hrSorted, ts), pos: p))
            }
        } else {
            var lastTs = Int.min
            for s in hrSorted where s.ts > lastTs {
                points.append(TP(ts: s.ts, bpm: s.bpm, pos: nil))
                lastTs = s.ts
            }
            if points.isEmpty {
                points = [TP(ts: startTs, bpm: nil, pos: nil), TP(ts: endTs, bpm: nil, pos: nil)]
            }
        }

        let computedAvg = avgHr ?? (hrSorted.isEmpty ? nil
            : Int((Double(hrSorted.map(\.bpm).reduce(0, +)) / Double(hrSorted.count)).rounded()))
        let computedMax = maxHr ?? hrSorted.map(\.bpm).max()

        var x = """
        <?xml version="1.0" encoding="UTF-8"?>
        <TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2">
          <Activities>
            <Activity Sport="\(StravaSync.tcxSport(forNoop: sport))">
              <Id>\(iso(startTs))</Id>
              <Lap StartTime="\(iso(startTs))">
                <TotalTimeSeconds>\(total)</TotalTimeSeconds>
                <DistanceMeters>\(fmt(distanceM ?? 0))</DistanceMeters>
                <Calories>\(Int((energyKcal ?? 0).rounded()))</Calories>

        """
        if let a = computedAvg { x += "        <AverageHeartRateBpm><Value>\(a)</Value></AverageHeartRateBpm>\n" }
        if let m = computedMax { x += "        <MaximumHeartRateBpm><Value>\(m)</Value></MaximumHeartRateBpm>\n" }
        x += "        <Intensity>Active</Intensity>\n        <TriggerMethod>Manual</TriggerMethod>\n        <Track>\n"
        for p in points {
            x += "          <Trackpoint><Time>\(iso(p.ts))</Time>"
            if let pos = p.pos {
                x += "<Position><LatitudeDegrees>\(fmt(pos.lat, 7))</LatitudeDegrees><LongitudeDegrees>\(fmt(pos.lon, 7))</LongitudeDegrees></Position>"
            }
            if let b = p.bpm { x += "<HeartRateBpm><Value>\(b)</Value></HeartRateBpm>" }
            x += "</Trackpoint>\n"
        }
        x += """
                </Track>
              </Lap>
              <Creator xsi:type="Device_t" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><Name>NOOP</Name></Creator>
            </Activity>
          </Activities>
        </TrainingCenterDatabase>

        """
        return Data(x.utf8)
    }

    /// Nearest HR sample within 30 s, else nil (never invent HR across a gap).
    static func nearestBpm(_ sorted: [ActivityHRSample], _ ts: Int) -> Int? {
        guard !sorted.isEmpty else { return nil }
        var lo = 0, hi = sorted.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].ts < ts { lo = mid + 1 } else { hi = mid }
        }
        var best = sorted[lo]
        if lo > 0, abs(sorted[lo - 1].ts - ts) < abs(best.ts - ts) { best = sorted[lo - 1] }
        return abs(best.ts - ts) <= 30 ? best.bpm : nil
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()
    static func iso(_ ts: Int) -> String { isoFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts))) }
    static func fmt(_ v: Double, _ places: Int = 1) -> String {
        String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), v)
    }
}

// MARK: - Helpers

enum StravaJSON {
    static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double, d.isFinite { return Int(d) }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }
    static func int64(_ v: Any?) -> Int64? {
        if let i = v as? Int64 { return i }
        if let i = v as? Int { return Int64(i) }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }
    static func double(_ v: Any?) -> Double? {
        if let d = v as? Double, d.isFinite { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        return nil
    }
}

enum StravaHTTP {
    static func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        req.httpBody = fields.sorted { $0.key < $1.key }
            .map { "\(enc($0.key))=\(enc($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        return req
    }
}
