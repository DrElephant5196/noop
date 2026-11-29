import XCTest
@testable import StrandImport

final class StravaAPITests: XCTestCase {

    // MARK: OAuth

    func testAuthorizeURLCarriesScopesRedirectAndState() throws {
        let url = StravaOAuth.authorizeURL(clientId: "12345", state: "abc")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let q = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(url.host, "www.strava.com")
        XCTAssertEqual(q["client_id"], "12345")
        XCTAssertEqual(q["redirect_uri"], "noop://localhost/strava")
        XCTAssertEqual(q["response_type"], "code")
        XCTAssertEqual(q["scope"], "read,activity:read_all,activity:write")
        XCTAssertEqual(q["state"], "abc")
    }

    func testCallbackParsingValidatesState() throws {
        let ok = URL(string: "noop://localhost/strava?state=s1&code=CODE&scope=read,activity:write")!
        let cb = try StravaOAuth.parseCallback(ok, expectedState: "s1")
        XCTAssertEqual(cb.code, "CODE")
        XCTAssertEqual(cb.grantedScope, "read,activity:write")

        XCTAssertThrowsError(try StravaOAuth.parseCallback(ok, expectedState: "other"))
        let denied = URL(string: "noop://localhost/strava?state=s1&error=access_denied")!
        XCTAssertThrowsError(try StravaOAuth.parseCallback(denied, expectedState: "s1")) { err in
            XCTAssertEqual(err as? StravaError, .authFailed("access_denied"))
        }
    }

    func testTokenExchangeIsFormEncoded() throws {
        let req = StravaOAuth.tokenExchangeRequest(.init(clientId: "1", clientSecret: "a+b/c"), code: "x=y")
        XCTAssertEqual(req.httpMethod, "POST")
        let body = String(data: req.httpBody!, encoding: .utf8)!
        XCTAssertTrue(body.contains("client_secret=a%2Bb%2Fc"))
        XCTAssertTrue(body.contains("code=x%3Dy"))
        XCTAssertTrue(body.contains("grant_type=authorization_code"))
    }

    func testTokenResponseParsing() throws {
        let json = """
        {"token_type":"Bearer","expires_at":1700000000,"expires_in":21600,"refresh_token":"r1",
         "access_token":"a1","athlete":{"id":1,"firstname":"Sam","lastname":"Lee"}}
        """
        let t = try StravaOAuth.parseTokenResponse(Data(json.utf8), grantedScope: "read,activity:write")
        XCTAssertEqual(t.accessToken, "a1")
        XCTAssertEqual(t.refreshToken, "r1")
        XCTAssertEqual(t.expiresAt, 1_700_000_000)
        XCTAssertEqual(t.athleteName, "Sam Lee")
        XCTAssertTrue(t.canUpload)
        XCTAssertTrue(t.isExpired(now: Date(timeIntervalSince1970: 1_699_999_900)))   // inside 5-min skew
        XCTAssertFalse(t.isExpired(now: Date(timeIntervalSince1970: 1_699_000_000)))
        XCTAssertThrowsError(try StravaOAuth.parseTokenResponse(Data(#"{"message":"Bad Request"}"#.utf8)))
    }

    // MARK: Activities & streams

    let activitiesJSON = """
    [{"id":111,"name":"Morning Run","sport_type":"TrailRun","type":"Run","start_date":"2026-11-20T07:00:00Z",
      "elapsed_time":3600,"moving_time":3400,"distance":10000.5,"average_heartrate":148.6,"max_heartrate":181.0,
      "has_heartrate":true,"external_id":"garmin_123.fit","map":{"summary_polyline":"abc"}},
     {"id":222,"name":"NOOP upload","type":"Ride","start_date":"2026-11-21T07:00:00Z","elapsed_time":1800,
      "distance":0,"has_heartrate":true,"external_id":"noop-1763708400-cycling","map":{"summary_polyline":""}},
     {"id":"bad"}]
    """

    func testActivitiesParse() throws {
        let acts = try StravaParse.activities(Data(activitiesJSON.utf8))
        XCTAssertEqual(acts.count, 2)                       // the malformed entry is dropped
        let run = acts[0]
        XCTAssertEqual(run.id, 111)
        XCTAssertEqual(run.sportType, "TrailRun")
        XCTAssertEqual(run.noopSport, "Running")
        XCTAssertEqual(run.avgHr, 149)
        XCTAssertEqual(run.maxHr, 181)
        XCTAssertEqual(run.distanceM, 10000.5)
        XCTAssertEqual(run.end.timeIntervalSince(run.start), 3600)
        XCTAssertTrue(run.hasMap)
        XCTAssertFalse(run.isFromNoop)

        let ride = acts[1]
        XCTAssertEqual(ride.sportType, "Ride")              // falls back to legacy `type`
        XCTAssertNil(ride.distanceM)                        // 0 distance → nil, never a fake 0 km
        XCTAssertTrue(ride.isFromNoop)                      // our own upload: pull must skip it
    }

    func testStreamsParseToAbsoluteTime() throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let json = """
        {"time":{"data":[0,1,2,3]},"heartrate":{"data":[120,300,125,130]},
         "latlng":{"data":[[51.5,-0.1],[51.6,-0.2],[999,0]]}}
        """
        let s = try StravaParse.streams(Data(json.utf8), start: start)
        XCTAssertEqual(s.hr, [ActivityHRSample(ts: 1_000_000, bpm: 120),
                              ActivityHRSample(ts: 1_000_002, bpm: 125),
                              ActivityHRSample(ts: 1_000_003, bpm: 130)])   // 300 bpm rejected
        XCTAssertEqual(s.route, [RoutePoint(lat: 51.5, lon: -0.1), RoutePoint(lat: 51.6, lon: -0.2)])
    }

    func testActivityFileMappingFillsHrFromStreams() throws {
        var a = try StravaParse.activities(Data(activitiesJSON.utf8))[0]
        a.avgHr = nil; a.maxHr = nil
        let streams = StravaStreams(hr: [.init(ts: 1, bpm: 100), .init(ts: 2, bpm: 140)],
                                    route: [.init(lat: 1, lon: 1), .init(lat: 2, lon: 2)])
        let f = StravaSync.activityFile(a, streams: streams)
        XCTAssertEqual(f.avgHr, 120)
        XCTAssertEqual(f.maxHr, 140)
        XCTAssertEqual(f.hrSampleCount, 2)
        XCTAssertEqual(f.gpsPointCount, 2)
        XCTAssertEqual(f.sport, "Running")
        XCTAssertEqual(f.durationS, 3600)
    }

    func testImportNoteGuardsAgainstPushLoop() throws {
        let a = try StravaParse.activities(Data(activitiesJSON.utf8))[0]
        let note = StravaSync.importNote(a, hrSamples: 10, gpsPoints: 5)
        XCTAssertTrue(StravaSync.isStravaImport(notes: note))
        XCTAssertTrue(note.contains("strava.com/activities/111"))
        XCTAssertFalse(StravaSync.isStravaImport(notes: "Imported GPX · 8 km"))
        XCTAssertFalse(StravaSync.isStravaImport(notes: nil))
    }

    func testSportMapping() {
        XCTAssertEqual(StravaSync.noopSport(fromStrava: "VirtualRide"), "Cycling")
        XCTAssertEqual(StravaSync.noopSport(fromStrava: "WeightTraining"), "Strength Training")
        XCTAssertEqual(StravaSync.noopSport(fromStrava: "StandUpPaddling"), "Stand Up Paddling")
        XCTAssertEqual(StravaSync.tcxSport(forNoop: "Running"), "Running")
        XCTAssertEqual(StravaSync.tcxSport(forNoop: "Cycling"), "Biking")
        XCTAssertEqual(StravaSync.tcxSport(forNoop: "Strength Training"), "Other")
        XCTAssertEqual(StravaSync.externalId(startTs: 42, sport: "Strength Training"), "noop-42-strength-training")
    }

    // MARK: Uploads

    func testUploadStateParsing() throws {
        XCTAssertEqual(try StravaParse.uploadState(Data(#"{"id":9,"status":"Your activity is still being processed.","error":null,"activity_id":null}"#.utf8)),
                       .processing(uploadId: 9))
        XCTAssertEqual(try StravaParse.uploadState(Data(#"{"id":9,"error":null,"activity_id":77}"#.utf8)),
                       .done(activityId: 77))
        XCTAssertEqual(try StravaParse.uploadState(Data(#"{"id":9,"error":"noop-1.tcx duplicate of <a href='/activities/555'>Run</a>","activity_id":null}"#.utf8)),
                       .duplicate(activityId: 555))
        XCTAssertEqual(try StravaParse.uploadState(Data(#"{"id":9,"error":"Malformed","activity_id":null}"#.utf8)),
                       .failed("Malformed"))
    }

    func testUploadRequestIsMultipartWithTcx() {
        let req = StravaRequests.upload(token: "T", tcx: Data("<tcx/>".utf8), name: "Run · NOOP",
                                        externalId: "noop-1-running", description: "d", boundary: "B")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer T")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=B")
        let body = String(data: req.httpBody!, encoding: .utf8)!
        XCTAssertTrue(body.contains("name=\"data_type\"\r\n\r\ntcx\r\n"))
        XCTAssertTrue(body.contains("name=\"external_id\"\r\n\r\nnoop-1-running\r\n"))
        XCTAssertTrue(body.contains("<tcx/>"))
        XCTAssertTrue(body.hasSuffix("--B--\r\n"))
    }

    func testTcxFromHrOnly() throws {
        let hr = (0..<5).map { ActivityHRSample(ts: 1_000 + $0 * 10, bpm: 100 + $0) }
        let xml = String(data: StravaTCX.build(startTs: 1_000, endTs: 1_040, sport: "Cycling", hr: hr, route: [],
                                               distanceM: nil, energyKcal: 250, avgHr: nil, maxHr: nil), encoding: .utf8)!
        XCTAssertTrue(xml.contains("<Activity Sport=\"Biking\">"))
        XCTAssertTrue(xml.contains("<TotalTimeSeconds>40</TotalTimeSeconds>"))
        XCTAssertTrue(xml.contains("<Calories>250</Calories>"))
        XCTAssertTrue(xml.contains("<AverageHeartRateBpm><Value>102</Value></AverageHeartRateBpm>"))
        XCTAssertTrue(xml.contains("<MaximumHeartRateBpm><Value>104</Value></MaximumHeartRateBpm>"))
        XCTAssertEqual(xml.components(separatedBy: "<Trackpoint>").count - 1, 5)
        XCTAssertTrue(xml.contains("<Time>1970-01-01T00:16:40Z</Time>"))
        // Must be well-formed XML.
        XCTAssertNoThrow(try XMLDocumentCheck.parse(xml))
    }

    func testTcxWithRouteAttachesNearestHrOnly() throws {
        let route = [RoutePoint(lat: 1, lon: 1), RoutePoint(lat: 1.001, lon: 1.001), RoutePoint(lat: 1.002, lon: 1.002)]
        let hr = [ActivityHRSample(ts: 0, bpm: 110)]            // only near the first point
        let xml = String(data: StravaTCX.build(startTs: 0, endTs: 600, sport: "Running", hr: hr, route: route,
                                               distanceM: 300, energyKcal: nil, avgHr: nil, maxHr: nil), encoding: .utf8)!
        XCTAssertEqual(xml.components(separatedBy: "<Position>").count - 1, 3)
        XCTAssertEqual(xml.components(separatedBy: "<HeartRateBpm>").count - 1, 1)   // no HR invented across the gap
        XCTAssertTrue(xml.contains("<LatitudeDegrees>1.0010000</LatitudeDegrees>"))
        XCTAssertNoThrow(try XMLDocumentCheck.parse(xml))
    }

    func testNearestBpmWindow() {
        let s = [ActivityHRSample(ts: 10, bpm: 1), ActivityHRSample(ts: 50, bpm: 2)]
        XCTAssertEqual(StravaTCX.nearestBpm(s, 12), 1)
        XCTAssertEqual(StravaTCX.nearestBpm(s, 45), 2)
        XCTAssertNil(StravaTCX.nearestBpm(s, 200))
        XCTAssertNil(StravaTCX.nearestBpm([], 0))
    }
}

/// Minimal well-formedness check that works on every platform (XMLParser is in Foundation everywhere).
enum XMLDocumentCheck {
    struct Malformed: Error {}
    static func parse(_ s: String) throws {
        let p = XMLParser(data: Data(s.utf8))
        guard p.parse() else { throw Malformed() }
    }
}
