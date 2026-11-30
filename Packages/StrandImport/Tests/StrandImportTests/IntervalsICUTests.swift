import XCTest
@testable import StrandImport

final class IntervalsICUTests: XCTestCase {

    func testBasicAuthUsesApiKeyUsername() {
        // base64("API_KEY:abc123")
        XCTAssertEqual(IcuRequests.authorization(apiKey: " abc123\n"), "Basic QVBJX0tFWTphYmMxMjM=")
        let r = IcuRequests.activities(apiKey: "abc123", oldest: "2026-11-01", newest: "2026-11-30", limit: 10)
        XCTAssertEqual(r.url?.path, "/api/v1/athlete/0/activities")
        let q = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(q.first { $0.name == "oldest" }?.value, "2026-11-01")
        XCTAssertEqual(q.first { $0.name == "limit" }?.value, "10")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Basic QVBJX0tFWTphYmMxMjM=")
        XCTAssertEqual(IcuRequests.intervals(apiKey: "k", activityId: "i123").url?.path, "/api/v1/activity/i123/intervals")
        let ev = IcuRequests.events(apiKey: "k", oldest: "2026-11-30", newest: "2026-12-06")
        XCTAssertTrue(ev.url!.absoluteString.contains("category=WORKOUT,RACE_A,RACE_B,RACE_C"))
    }

    let activitiesJSON = """
    [{"id":"i111","name":"Endurance ride","type":"VirtualRide","start_date_local":"2026-11-29T13:41:00",
      "source":"OAUTH_CLIENT","moving_time":11051,"elapsed_time":11051,"distance":80000.0,"total_elevation_gain":570,
      "average_heartrate":147,"max_heartrate":168,"average_cadence":84.2,"calories":1829,"icu_training_load":128,
      "icu_average_watts":165,"icu_weighted_avg_watts":168,"icu_intensity":64.6,"icu_ftp":260,
      "icu_variability_index":1.01,"icu_efficiency_factor":1.14,"decoupling":3.2,"trimp":271.0,
      "icu_ctl":39.4,"icu_atl":50.1,"icu_zone_times":[{"id":"Z1","secs":600},{"id":"Z2","secs":9800}],
      "icu_hr_zone_times":[300,9000,1700]},
     {"id":"i222","start_date_local":"2026-11-28T08:00:00","source":"STRAVA","_note":"STRAVA activities are not available via the API"},
     {"id":"i333","name":"Strength","type":"WeightTraining","start_date_local":"2026-11-24T18:00:00","source":"WAHOO",
      "moving_time":2700,"icu_training_load":20,"icu_intensity":null,"average_heartrate":null},
     {"name":"no id"}]
    """

    func testActivitiesParse() throws {
        let a = try IcuParse.activities(Data(activitiesJSON.utf8))
        XCTAssertEqual(a.count, 3)
        let ride = a[0]
        XCTAssertEqual(ride.day, "2026-11-29")
        XCTAssertTrue(ride.isRide)
        XCTAssertEqual(ride.npWatts, 168)
        XCTAssertEqual(ride.intensityPct, 64.6)
        XCTAssertEqual(ride.load, 128)
        XCTAssertEqual(ride.powerZoneSecs, [600, 9800])
        XCTAssertEqual(ride.hrZoneSecs, [300, 9000, 1700])
        XCTAssertEqual(ride.durationS, 11051)
        XCTAssertFalse(ride.isStravaRestricted)

        XCTAssertTrue(a[1].isStravaRestricted)          // the Strava stub
        XCTAssertNil(a[2].avgHr)                         // JSON null → nil, never 0
        XCTAssertNil(a[2].intensityPct)
        XCTAssertFalse(a[2].isRide)
    }

    func testIntensityFractionIsNormalisedToPercent() throws {
        let a = try IcuParse.activities(Data(#"[{"id":"x","start_date_local":"2026-01-01T00:00:00","icu_intensity":0.82}]"#.utf8))
        XCTAssertEqual(a[0].intensityPct!, 82, accuracy: 0.0001)
    }

    func testIntervalsParse() throws {
        let json = """
        {"id":"i111","icu_intervals":[
          {"type":"WORK","label":"","start_time":600,"moving_time":1320,"average_watts":228,"weighted_average_watts":230,
           "average_heartrate":158,"max_heartrate":166,"intensity":88,"zone":3},
          {"type":"RECOVERY","start_time":1920,"elapsed_time":300,"average_watts":120}]}
        """
        let i = try IcuParse.intervals(Data(json.utf8))
        XCTAssertEqual(i.count, 2)
        XCTAssertTrue(i[0].isWork)
        XCTAssertNil(i[0].label)                          // empty label → nil
        XCTAssertEqual(i[0].npWatts, 230)
        XCTAssertEqual(i[0].intensityPct, 88)
        XCTAssertEqual(i[1].movingS, 300)                 // falls back to elapsed_time
        XCTAssertFalse(i[1].isWork)
    }

    func testWellnessParseAndForm() throws {
        let json = """
        [{"id":"2026-11-30","ctl":39.0,"atl":50.0,"rampRate":2.1,"restingHR":56,"hrv":41.0,"sleepSecs":30600,"sleepScore":88},
         {"id":"2026-11-29","ctl":38.5,"atl":47.0},
         {"id":"bad"}]
        """
        let w = try IcuParse.wellness(Data(json.utf8))
        XCTAssertEqual(w.map(\.date), ["2026-11-29", "2026-11-30"])  // sorted ascending
        XCTAssertEqual(w[1].form, -11)
        XCTAssertEqual(w[1].sleepSecs, 30600)
        XCTAssertNil(w[0].restingHR)
    }

    func testEventsParse() throws {
        let json = """
        [{"id":7,"start_date_local":"2026-12-05T00:00:00","category":"WORKOUT","name":"Long ride","type":"Ride","moving_time":10800,"icu_training_load":150},
         {"id":8,"start_date_local":"2027-10-03T00:00:00","category":"RACE_A","name":"Sample Fondo"},
         {"id":9}]
        """
        let e = try IcuParse.events(Data(json.utf8))
        XCTAssertEqual(e.count, 2)
        XCTAssertEqual(e[0].day, "2026-12-05")
        XCTAssertFalse(e[0].isRace)
        XCTAssertTrue(e[1].isRace)
    }

    func testWellnessUpdateBodyOnlyCarriesSetFields() throws {
        let u = IcuWellnessUpdate(date: "2026-11-30", restingHR: 56, hrv: 41.26, sleepSecs: 30600, readiness: 46.4)
        let r = IcuRequests.putWellness(apiKey: "k", u)
        XCTAssertEqual(r.httpMethod, "PUT")
        XCTAssertEqual(r.url?.path, "/api/v1/athlete/0/wellness/2026-11-30")
        let o = try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
        XCTAssertEqual(o["id"] as? String, "2026-11-30")
        XCTAssertEqual(o["restingHR"] as? Int, 56)
        XCTAssertEqual(o["hrv"] as? Double, 41.3)
        XCTAssertEqual(o["readiness"] as? Double, 46)
        XCTAssertNil(o["sleepScore"])                     // not set → not sent, never overwritten with null
        XCTAssertTrue(IcuWellnessUpdate(date: "2026-11-30").isEmpty)
    }

    func testWeekIsMondayToSunday() {
        XCTAssertEqual(IcuDates.week(containing: "2026-11-30"),     // a Monday
                       ["2026-11-30", "2026-12-01", "2026-12-02", "2026-12-03", "2026-12-04", "2026-12-05", "2026-12-06"])
        XCTAssertEqual(IcuDates.week(containing: "2026-11-29").first, "2026-11-23")   // Sunday → previous Monday
        XCTAssertEqual(IcuDates.shortWeekday("2026-11-29"), "Sun")
        XCTAssertEqual(IcuDates.daysBetween("2026-11-29", "2027-10-03"), 308)
        XCTAssertEqual(IcuDates.adding(-42, to: "2026-11-30"), "2026-10-19")
    }

    func testSnapshotAssembly() throws {
        let acts = try IcuParse.activities(Data(activitiesJSON.utf8))
        let well = [IcuWellness(date: "2026-10-18", ctl: 30), IcuWellness(date: "2026-11-29", ctl: 39.4, atl: 50.1),
                    IcuWellness(date: "2026-11-30", ctl: nil)]
        let events = [IcuEvent(id: 1, startLocal: "2026-11-28T00:00:00", category: "WORKOUT", name: "Long", movingS: 10800),
                      IcuEvent(id: 2, startLocal: "2026-11-24T00:00:00", category: "WORKOUT", name: "Strength", movingS: 2700),
                      IcuEvent(id: 3, startLocal: "2027-10-03T00:00:00", category: "RACE_A", name: "Gran Fondo")]
        let week = IcuDates.week(containing: "2026-11-29")
        let s = IcuSnapshot.assemble(today: "2026-11-29", weekDays: week, wellness: well, activities: acts,
                                     events: events, lastRideIntervals: [], fetchedAt: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(s.fitness?.date, "2026-11-29")
        XCTAssertEqual(s.fitness6wAgoCtl, 30)
        XCTAssertEqual(s.lastRide?.id, "i111")
        XCTAssertEqual(s.restrictedCount, 1)
        XCTAssertEqual(s.nextRace?.name, "Gran Fondo")
        XCTAssertEqual(s.weekDone.map(\.id).sorted(), ["i111", "i333"])   // Strava stub excluded
        XCTAssertEqual(s.weekPlannedHours, 3.75, accuracy: 0.001)
        XCTAssertEqual(s.weekDoneHours, (11051 + 2700) / 3600.0, accuracy: 0.001)
        let cells = s.weekCells
        XCTAssertEqual(cells.count, 7)
        XCTAssertEqual(cells[1].plannedName, "Strength")    // Tue 24
        XCTAssertEqual(cells[1].doneMin, 45)
        XCTAssertEqual(cells[6].doneMin, 184)               // Sun 29

        // Cache round-trip.
        XCTAssertEqual(IcuSnapshot.decode(s.encoded()), s)
    }
}
