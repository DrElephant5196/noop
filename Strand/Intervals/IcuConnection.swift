import Foundation
import Combine
import Security
import StrandImport
import WhoopStore

// intervals.icu connection (fork addition). The athlete pastes their personal API key (intervals.icu →
// Settings → Developer Settings); it lives in the Keychain only. A sync pulls fitness/form, this week's
// plan and done sessions, the latest ride's analysis and the next race into a small on-device snapshot the
// home screen draws from. Optionally, NOOP's daily recovery/HRV/RHR/sleep are written back to intervals.icu
// wellness so that history continues after a WHOOP subscription ends.

/// Keychain storage for the intervals.icu API key.
enum IcuKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.noop.intervals-icu",
        kSecAttrAccount as String: "api-key",
    ]

    static var apiKey: String? {
        var q = query
        q[kSecReturnData as String] = kCFBooleanTrue
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = Data(trimmed.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func clear() { SecItemDelete(query as CFDictionary) }
}

enum IcuPrefs {
    static let snapshotKey = "noop.icu.snapshot"
    static let pushWellnessKey = "noop.icu.pushWellness"
    static let lastSyncKey = "noop.icu.lastSyncAt"
    static let lastStatusKey = "noop.icu.lastStatus"
}

/// Thin URLSession wrapper. Request building + parsing live in `StrandImport.IntervalsICU`.
struct IcuClient {
    let apiKey: String
    var session: URLSession = .shared

    func send(_ req: URLRequest) async throws -> Data {
        let (data, resp): (Data, URLResponse)
        do { (data, resp) = try await session.data(for: req) }
        catch { throw IcuError.network(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw IcuError.unauthorized }
        guard (200..<300).contains(code) else {
            throw IcuError.http(code, String((String(data: data, encoding: .utf8) ?? "").prefix(200)))
        }
        return data
    }

    /// Pull everything the home screen needs and assemble a snapshot.
    func fetchSnapshot(now: Date = Date()) async throws -> IcuSnapshot {
        let today = IcuDates.localToday(now)
        let week = IcuDates.week(containing: today)
        let actFrom = IcuDates.adding(-14, to: week.first ?? today) ?? today
        let wellFrom = IcuDates.adding(-50, to: today) ?? today
        let eventsTo = IcuDates.adding(400, to: today) ?? today

        async let actData = send(IcuRequests.activities(apiKey: apiKey, oldest: actFrom, newest: today))
        async let wellData = send(IcuRequests.wellness(apiKey: apiKey, oldest: wellFrom, newest: today))
        async let evData = send(IcuRequests.events(apiKey: apiKey, oldest: week.first ?? today, newest: eventsTo))
        let activities = try IcuParse.activities(try await actData)
        let wellness = try IcuParse.wellness(try await wellData)
        let events = try IcuParse.events(try await evData)

        var snap = IcuSnapshot.assemble(today: today, weekDays: week, wellness: wellness, activities: activities,
                                        events: events, lastRideIntervals: [], fetchedAt: now)
        if let ride = snap.lastRide {
            snap.lastRideIntervals = (try? IcuParse.intervals(try await send(IcuRequests.intervals(apiKey: apiKey, activityId: ride.id)))) ?? []
        }
        return snap
    }
}

/// App-wide intervals.icu state: the cached snapshot the home screen observes, plus the Data Sources
/// card's connect / sync / write-back controls.
@MainActor
final class IcuConnection: ObservableObject {
    static let shared = IcuConnection()

    @Published private(set) var snapshot: IcuSnapshot? =
        IcuSnapshot.decode(UserDefaults.standard.data(forKey: IcuPrefs.snapshotKey))
    @Published private(set) var isConnected = IcuKeychain.apiKey != nil
    @Published private(set) var busy = false
    @Published var status: String? = UserDefaults.standard.string(forKey: IcuPrefs.lastStatusKey)
    @Published var failed = false
    @Published var pushWellness = UserDefaults.standard.bool(forKey: IcuPrefs.pushWellnessKey) {
        didSet { UserDefaults.standard.set(pushWellness, forKey: IcuPrefs.pushWellnessKey) }
    }

    /// Minimum gap between automatic foreground syncs.
    static let autoInterval: TimeInterval = 15 * 60

    /// Save the key and verify it with a real sync.
    func connect(apiKey: String, repo: Repository) {
        guard IcuKeychain.save(apiKey) else {
            setStatus("Paste the API key from intervals.icu → Settings → Developer Settings.", failed: true); return
        }
        isConnected = true
        sync(repo: repo)
    }

    func disconnect() {
        IcuKeychain.clear()
        UserDefaults.standard.removeObject(forKey: IcuPrefs.snapshotKey)
        UserDefaults.standard.removeObject(forKey: IcuPrefs.lastSyncKey)
        isConnected = false
        snapshot = nil
        pushWellness = false
        setStatus("Disconnected from intervals.icu.", failed: false)
    }

    /// Foreground hook: sync if connected and the last sync is older than `autoInterval`.
    func autoSync(repo: Repository) {
        let last = UserDefaults.standard.double(forKey: IcuPrefs.lastSyncKey)
        guard isConnected, !busy, Date().timeIntervalSince1970 - last >= Self.autoInterval else { return }
        sync(repo: repo)
    }

    func sync(repo: Repository) {
        guard let key = IcuKeychain.apiKey else { setStatus(IcuError.noKey.errorDescription, failed: true); return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            let client = IcuClient(apiKey: key)
            do {
                let snap = try await client.fetchSnapshot()
                snapshot = snap
                UserDefaults.standard.set(snap.encoded(), forKey: IcuPrefs.snapshotKey)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: IcuPrefs.lastSyncKey)
                var line = "Synced"
                if let f = snap.fitness?.ctl { line += " · Fitness \(Int(f.rounded()))" }
                line += " · \(snap.weekDone.count) session(s) this week"
                if snap.restrictedCount > 0 {
                    line += " · \(snap.restrictedCount) recent activit\(snap.restrictedCount == 1 ? "y" : "ies") came via Strava and can't be read"
                }
                if pushWellness {
                    let n = await pushRecentWellness(client: client, repo: repo)
                    if n > 0 { line += " · sent \(n) day(s) of wellness" }
                }
                setStatus(line, failed: false)
            } catch {
                setStatus((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, failed: true)
            }
        }
    }

    /// Write the last 3 days of NOOP's strap-derived recovery / HRV / resting HR / sleep to intervals.icu.
    private func pushRecentWellness(client: IcuClient, repo: Repository) async -> Int {
        let today = IcuDates.localToday()
        let days = (0..<3).compactMap { IcuDates.adding(-$0, to: today) }
        let perf = await repo.exploreSeries(key: "sleep_performance", source: "my-whoop", days: 5)
        let perfByDay = Dictionary(perf.map { ($0.day, $0.value) }, uniquingKeysWith: { _, b in b })
        var sent = 0
        for day in days {
            guard let d = repo.days.first(where: { $0.day == day }) else { continue }
            let update = IcuWellnessUpdate(
                date: day,
                restingHR: d.restingHr,
                hrv: d.avgHrv,
                sleepSecs: d.totalSleepMin.map { Int(($0 * 60).rounded()) },
                sleepScore: perfByDay[day],
                readiness: d.recovery)
            guard !update.isEmpty else { continue }
            if (try? await client.send(IcuRequests.putWellness(apiKey: client.apiKey, update))) != nil { sent += 1 }
        }
        return sent
    }

    private func setStatus(_ s: String?, failed: Bool) {
        status = s
        self.failed = failed
        UserDefaults.standard.set(s, forKey: IcuPrefs.lastStatusKey)
    }
}
