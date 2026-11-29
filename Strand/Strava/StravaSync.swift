import Foundation
import Combine
import StrandImport
import WhoopStore
import WhoopProtocol
#if os(iOS)
import UIKit
#endif

/// Persisted (non-secret) Strava sync state. Secrets live in `StravaKeychain`.
enum StravaPrefs {
    static let lastPullAfterKey = "noop.strava.lastPullAfter"
    static let pushSinceKey = "noop.strava.pushSince"
    static let uploadedKey = "noop.strava.uploadedIds"
    static let autoUploadKey = "noop.strava.autoUpload"
    static let lastSyncAtKey = "noop.strava.lastSyncAt"
    static let lastSummaryKey = "noop.strava.lastSummary"

    static var defaults: UserDefaults { .standard }

    static var uploadedIds: Set<String> {
        get { Set(defaults.stringArray(forKey: uploadedKey) ?? []) }
        set { defaults.set(Array(newValue.sorted().suffix(1000)), forKey: uploadedKey) }
    }
}

/// The sync itself: pull Strava activities into NOOP, push NOOP workouts (with strap HR) to Strava.
/// UI-free so both the Data Sources card and the foreground auto-sync can call it.
enum StravaSyncEngine {

    struct Summary {
        var imported = 0
        var uploaded = 0
        var skippedOwn = 0
        var failures: [String] = []
        var moreToPull = false

        var text: String {
            var parts = ["Imported \(imported) from Strava", "uploaded \(uploaded) to Strava"]
            if moreToPull { parts.append("more to import — sync again in 15 min (Strava rate limit)") }
            if !failures.isEmpty { parts.append("\(failures.count) problem(s): \(failures.prefix(2).joined(separator: "; "))") }
            return parts.joined(separator: " · ")
        }
    }

    /// Max stream fetches per run. Strava allows 100 read requests / 15 min; leave room for list calls.
    static let maxStreamFetchesPerRun = 80

    @MainActor
    static func run(repo: Repository, registerDevice: @escaping (PairedDevice) -> Void,
                    progress: ((String) -> Void)? = nil) async throws -> Summary {
        guard let creds = StravaKeychain.credentials else { throw StravaError.notConfigured }
        guard StravaKeychain.tokens != nil else { throw StravaError.notConnected }
        let client = StravaClient(credentials: creds)
        var summary = Summary()

        progress?("Checking Strava for new activities…")
        try await pull(client: client, repo: repo, registerDevice: registerDevice, summary: &summary, progress: progress)

        if StravaPrefs.defaults.bool(forKey: StravaPrefs.autoUploadKey), StravaKeychain.tokens?.canUpload == true {
            progress?("Uploading new NOOP workouts…")
            await push(client: client, repo: repo, summary: &summary, progress: progress)
        }

        await repo.refresh()
        StravaPrefs.defaults.set(Int(Date().timeIntervalSince1970), forKey: StravaPrefs.lastSyncAtKey)
        StravaPrefs.defaults.set(summary.text, forKey: StravaPrefs.lastSummaryKey)
        return summary
    }

    // MARK: - Pull (Strava → NOOP)

    @MainActor
    private static func pull(client: StravaClient, repo: Repository,
                             registerDevice: @escaping (PairedDevice) -> Void,
                             summary: inout Summary, progress: ((String) -> Void)?) async throws {
        let now = Int(Date().timeIntervalSince1970)
        let defaultAfter = now - StravaSync.initialLookbackDays * 86_400
        let storedAfter = StravaPrefs.defaults.integer(forKey: StravaPrefs.lastPullAfterKey)
        let after = storedAfter > 0 ? storedAfter : defaultAfter

        let list = try await client.activities(after: after).sorted { $0.start < $1.start }
        guard !list.isEmpty else { return }
        guard let store = await repo.storeHandle() else { throw StravaError.badResponse("local store unavailable") }

        var newAfter = after
        var streamFetches = 0
        var routes: [(route: WorkoutRoute, startTs: Int, sport: String)] = []
        var registered = false

        for (i, a) in list.enumerated() {
            if a.isFromNoop {
                summary.skippedOwn += 1
                newAfter = max(newAfter, Int(a.start.timeIntervalSince1970))
                continue
            }
            var streams: StravaStreams?
            if a.hasHeartrate || a.hasMap {
                if streamFetches >= maxStreamFetchesPerRun { summary.moreToPull = true; break }
                progress?("Importing \(a.name) (\(i + 1)/\(list.count))…")
                do {
                    streams = try await client.streams(for: a)
                    streamFetches += 1
                } catch StravaError.rateLimited {
                    summary.moreToPull = true; break
                }
            }
            let file = StravaSync.activityFile(a, streams: streams)
            let startTs = Int(a.start.timeIntervalSince1970)
            let sport = ActivityFileImporter.workoutSport(from: file.sport)
            let row = WorkoutRow(
                startTs: startTs, endTs: Int(a.end.timeIntervalSince1970), sport: sport,
                source: ActivityFileImporter.sourceId, durationS: file.durationS,
                energyKcal: file.energyKcal, avgHr: file.avgHr, maxHr: file.maxHr,
                strain: nil,   // never a fabricated strain; Effort comes from the measured HR below
                distanceM: file.distanceM, zonesJSON: nil,
                notes: StravaSync.importNote(a, hrSamples: file.hrSampleCount, gpsPoints: file.gpsPointCount),
                steps: nil)
            try await store.upsertWorkouts([row], deviceId: ActivityFileImporter.sourceId)
            if !file.hrSamples.isEmpty {
                let hr = file.hrSamples.map { HRSample(ts: $0.ts, bpm: $0.bpm) }
                _ = try? await store.insert(Streams(hr: hr), deviceId: ActivityFileImporter.sourceId)
            }
            if file.route.count >= 2 {
                let pts = file.route.map { RouteMath.LatLng($0.lat, $0.lon) }
                routes.append((route: WorkoutRoute(polyline: RouteMath.encode(pts), distanceM: RouteMath.totalMeters(pts)),
                               startTs: startTs, sport: sport))
            }
            if !registered {
                // Same registration the file importer does, so a Strava-only day can still own its Effort.
                registerDevice(PairedDevice(
                    id: ActivityFileImporter.sourceId, brand: "Workout files", model: "",
                    sourceKind: .activityFile, capabilities: [.hr], status: .paired,
                    addedAt: now, lastSeenAt: now))
                registered = true
            }
            summary.imported += 1
            newAfter = max(newAfter, startTs)
        }
        if !routes.isEmpty { RouteStore.storeAll(routes) }
        StravaPrefs.defaults.set(newAfter, forKey: StravaPrefs.lastPullAfterKey)
    }

    // MARK: - Push (NOOP → Strava)

    /// Workouts NOOP itself recorded (live sessions + detected bouts) since auto-upload was switched on.
    @MainActor
    private static func push(client: StravaClient, repo: Repository,
                             summary: inout Summary, progress: ((String) -> Void)?) async {
        let since = StravaPrefs.defaults.integer(forKey: StravaPrefs.pushSinceKey)
        guard since > 0 else { return }
        let now = Int(Date().timeIntervalSince1970)
        var done = StravaPrefs.uploadedIds
        let rows = await repo.workoutRows(days: 45).filter { r in
            let src = WorkoutSource.classify(r.source)
            return (src == .manual || src == .detected)
                && r.startTs >= since
                && r.endTs <= now - 120
                && (r.endTs - r.startTs) >= 300
                && !StravaSync.isStravaImport(notes: r.notes)
                && !done.contains(StravaSync.externalId(startTs: r.startTs, sport: r.sport))
        }
        for r in rows.sorted(by: { $0.startTs < $1.startTs }) {
            progress?("Uploading \(WorkoutSource.displaySport(r.sport))…")
            do {
                if try await upload(row: r, client: client, repo: repo) { summary.uploaded += 1 }
                done.insert(StravaSync.externalId(startTs: r.startTs, sport: r.sport))
                StravaPrefs.uploadedIds = done
            } catch StravaError.rateLimited {
                summary.failures.append("rate limited"); break
            } catch {
                summary.failures.append((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// Upload ONE workout. Returns false when there was nothing worth sending (no HR, no route).
    @MainActor
    @discardableResult
    static func upload(row r: WorkoutRow, client: StravaClient, repo: Repository) async throws -> Bool {
        let hr = await repo.hrSamples(from: r.startTs, to: r.endTs, limit: 20_000)
            .map { ActivityHRSample(ts: $0.ts, bpm: $0.bpm) }
        let route: [RoutePoint] = {
            guard let stored = RouteStore.load(startTs: r.startTs, sport: r.sport) else { return [] }
            return RouteMath.decode(stored.polyline).map { RoutePoint(lat: $0.lat, lon: $0.lon) }
        }()
        guard hr.count >= 30 || route.count >= 2 else { return false }
        let tcx = StravaTCX.build(startTs: r.startTs, endTs: r.endTs, sport: r.sport, hr: hr, route: route,
                                  distanceM: r.distanceM, energyKcal: r.energyKcal, avgHr: r.avgHr, maxHr: r.maxHr)
        let name = "\(WorkoutSource.displaySport(r.sport)) · NOOP"
        var desc = "Recorded with NOOP"
        if let s = r.strain { desc += " · Effort \(Int(s.rounded()))" }
        let state = try await client.upload(tcx: tcx, name: name,
                                            externalId: StravaSync.externalId(startTs: r.startTs, sport: r.sport),
                                            description: desc)
        if case .failed(let m) = state { throw StravaError.uploadFailed(m) }
        return true
    }

    /// Manual "Send to Strava" from a workout's detail screen.
    @MainActor
    static func uploadSingle(row: WorkoutRow, repo: Repository) async throws {
        guard let creds = StravaKeychain.credentials else { throw StravaError.notConfigured }
        guard let t = StravaKeychain.tokens else { throw StravaError.notConnected }
        guard t.canUpload else { throw StravaError.authFailed("upload permission wasn't granted — reconnect Strava and keep 'Upload activities' ticked") }
        let ok = try await upload(row: row, client: StravaClient(credentials: creds), repo: repo)
        guard ok else { throw StravaError.uploadFailed("this workout has no heart rate or GPS data to send") }
        var done = StravaPrefs.uploadedIds
        done.insert(StravaSync.externalId(startTs: row.startTs, sport: row.sport))
        StravaPrefs.uploadedIds = done
    }
}

/// Foreground auto-sync, throttled. Called from the app's "became active" handlers.
@MainActor
enum StravaAutoSync {
    private static var running = false
    static let minInterval = 30 * 60

    static func kick(model: AppModel) {
        guard !running, StravaKeychain.credentials != nil, StravaKeychain.tokens != nil else { return }
        let last = StravaPrefs.defaults.integer(forKey: StravaPrefs.lastSyncAtKey)
        guard Int(Date().timeIntervalSince1970) - last >= minInterval else { return }
        running = true
        Task { @MainActor in
            defer { running = false }
            _ = try? await StravaSyncEngine.run(repo: model.repo,
                                                registerDevice: { model.registerDevice($0, makeActive: false) })
        }
    }
}

/// Drives the Data Sources "Strava" card.
@MainActor
final class StravaConnectModel: ObservableObject {
    @Published var clientId = StravaKeychain.credentials?.clientId ?? ""
    @Published var clientSecret = StravaKeychain.credentials?.clientSecret ?? ""
    @Published var isConfigured = StravaKeychain.credentials != nil
    @Published var tokens = StravaKeychain.tokens
    @Published var busy = false
    @Published var status: String? = StravaPrefs.defaults.string(forKey: StravaPrefs.lastSummaryKey)
    @Published var failed = false
    @Published var autoUpload = StravaPrefs.defaults.bool(forKey: StravaPrefs.autoUploadKey) {
        didSet {
            StravaPrefs.defaults.set(autoUpload, forKey: StravaPrefs.autoUploadKey)
            // Only workouts recorded AFTER switching on are uploaded — never a surprise back-catalogue.
            if autoUpload, StravaPrefs.defaults.integer(forKey: StravaPrefs.pushSinceKey) == 0 {
                StravaPrefs.defaults.set(Int(Date().timeIntervalSince1970), forKey: StravaPrefs.pushSinceKey)
            }
            if !autoUpload { StravaPrefs.defaults.removeObject(forKey: StravaPrefs.pushSinceKey) }
        }
    }

    var isConnected: Bool { tokens != nil }

    func saveCredentials() {
        let c = StravaAppCredentials(clientId: clientId, clientSecret: clientSecret)
        guard c.isComplete else { status = "Enter both the Client ID and the Client Secret."; failed = true; return }
        isConfigured = StravaKeychain.saveCredentials(c)
        status = isConfigured ? "Saved. Now tap Connect Strava." : "Couldn't save to the Keychain."
        failed = !isConfigured
    }

    func connect(model: AppModel) {
        guard let creds = StravaKeychain.credentials else { status = StravaError.notConfigured.errorDescription; failed = true; return }
        setBusy(true); failed = false; status = "Opening Strava…"
        Task {
            do {
                tokens = try await StravaClient(credentials: creds).authorize()
                if tokens?.canUpload == false {
                    status = "Connected, read-only (upload permission not granted)."
                }
                await sync(model: model, alreadyBusy: true)
            } catch {
                fail(error)
            }
            setBusy(false)
        }
    }

    func syncNow(model: AppModel) {
        Task { await sync(model: model, alreadyBusy: false) }
    }

    private func sync(model: AppModel, alreadyBusy: Bool) async {
        if !alreadyBusy { setBusy(true) }
        failed = false
        do {
            let s = try await StravaSyncEngine.run(
                repo: model.repo,
                registerDevice: { model.registerDevice($0, makeActive: false) },
                progress: { [weak self] line in self?.status = line })
            status = s.text
            failed = !s.failures.isEmpty
        } catch {
            fail(error)
        }
        if !alreadyBusy { setBusy(false) }
    }

    /// Forget tokens + sync cursors. Imported workouts stay (they're yours; delete them per-workout).
    func disconnect() {
        StravaKeychain.clearTokens()
        for k in [StravaPrefs.lastPullAfterKey, StravaPrefs.pushSinceKey, StravaPrefs.lastSyncAtKey,
                  StravaPrefs.lastSummaryKey, StravaPrefs.autoUploadKey] {
            StravaPrefs.defaults.removeObject(forKey: k)
        }
        tokens = nil
        autoUpload = false
        status = "Disconnected from Strava."
        failed = false
    }

    func forgetCredentials() {
        disconnect()
        StravaKeychain.clearCredentials()
        clientId = ""; clientSecret = ""; isConfigured = false
        status = "Strava API keys removed."
    }

    private func fail(_ e: Error) {
        status = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
        failed = true
    }

    private func setBusy(_ b: Bool) {
        busy = b
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = b
        #endif
    }
}
