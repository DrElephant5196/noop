# This fork: Strava sync, intervals.icu and the Athlete home screen

This fork adds these things to NOOP:

1. **Strava two-way sync**: your Strava activities come into NOOP as workouts, with their heart rate, so
   they count toward Effort. Workouts NOOP records with your strap can be uploaded to Strava, with the
   strap's heart rate and the GPS route if there is one.
2. **intervals.icu**: ride analysis, fitness and form, your weekly plan and next race on the home screen,
   plus (optionally) your daily recovery, HRV, resting HR and sleep written back to intervals.icu.
3. **Athlete home screen and theme**: lime and purple on a dark background, a big GO HARD / GO STEADY /
   GO EASY / REST DAY call, and the scores named **Sleep · Recovery · Strain** with Strain on the 0–21
   scale. Other looks are under **Settings → Appearance → Preset** (Ember, Mint, Ocean and more).

## intervals.icu

1. On intervals.icu, open **Settings → Developer Settings** and copy your **API key**.
2. In NOOP, open **Data Sources → intervals.icu**, paste it and tap **Connect**.
3. NOOP refreshes when you open the app (at most every 15 minutes) or when you tap **Sync now**.

Only activities that reach intervals.icu directly (Wahoo, MyWhoosh, Garmin, Zwift, uploads) can be read.
Activities that arrived through Strava come back empty because of Strava's API terms; the status line
says how many.

**Send recovery, HRV, resting HR and sleep to intervals.icu** is off by default. Leave it off while
intervals.icu's own WHOOP connection is still sending those values, and switch it on once your WHOOP
subscription ends.

## 1. Create your Strava API app (one time, about 2 minutes)

1. Go to <https://www.strava.com/settings/api> while logged in to Strava.
2. Fill in:
   - **Application Name**: anything you like, e.g. "My NOOP".
   - **Category**: Training.
   - **Website**: any URL, e.g. `http://localhost`.
   - **Authorization Callback Domain**: `localhost`. This has to be exactly `localhost`, or sign-in fails
     with "invalid redirect_uri".
3. Save, then copy the **Client ID** (a number) and the **Client Secret**.

These keys are yours alone. The app keeps them in the Keychain on your device; they are not in this
repository or in the build.

## 2. Connect in the app

1. Open **Data Sources → Strava**.
2. Paste the Client ID and Client Secret, then tap **Save keys**.
3. Tap **Connect Strava**, sign in, and leave all the permission boxes ticked. "Upload your activities"
   is the one needed for sending workouts.
4. The first sync imports the last 30 days of Strava activities.
5. Optional: turn on **Auto-upload new NOOP workouts**. Only workouts recorded *after* you switch it on are
   sent, so nothing already on Strava gets duplicated.

After that, NOOP syncs by itself when you open it (at most every 30 minutes), or when you tap **Sync now**.
Any single workout can also be sent from its detail screen with **Send to Strava**.

### How it behaves

| Direction | What | Notes |
|---|---|---|
| Strava → NOOP | Every activity since the last sync, with HR + GPS streams | Stored like an imported workout file; it fills a day's Effort only when there's no strap HR that day |
| NOOP → Strava | Live sessions + detected workouts you record in NOOP | Sent as a TCX with the strap's per-second HR and the GPS route; skipped if it has no HR or GPS |
| Loop protection | NOOP never re-imports its own uploads, and never uploads something it imported from Strava | Uploads are tagged `noop-…` |
| Rate limits | Strava allows about 100 requests per 15 minutes | A big first import may say "more to import"; it carries on at the next sync |

**Disconnect** forgets the Strava sign-in and sync history but keeps workouts already imported.
**Remove API keys** also deletes your Client ID and Secret from the Keychain.

## 3. Build & install (no Xcode needed)

GitHub builds the apps for you:

1. In your fork on GitHub, open **Actions → Testing build (fork) → Run workflow** (branch `main`).
2. When it finishes (about 30–45 minutes), open **Releases → testing-latest** and download:
   - `NOOP-ios-unsigned-*.ipa` for iPhone. Install it with **AltStore** or **SideStore**, which sign it with
     your own free Apple ID. See [docs/IOS.md](docs/IOS.md).
   - `NOOP-macos-*.zip` for Mac. Unzip it, move NOOP to Applications, then run
     `xattr -dr com.apple.quarantine /Applications/NOOP.app` once.

## WHOOP 5.0 / MG note

With a 5.0 strap, live heart rate works today, so workouts you record in NOOP carry real HR to Strava.
Recovery, sleep staging and the deeper 5.0 metrics are still experimental upstream, and this fork
doesn't change that. Pull upstream updates now and then to pick up their progress (see below).

## Keeping up with upstream NOOP

```sh
git remote add upstream https://github.com/ryanbr/noop.git   # once
git fetch upstream
git merge upstream/main
git push
```

The fork's changes are small and kept in their own files (`Strand/Strava/`,
`Packages/StrandImport/Sources/StrandImport/StravaAPI.swift`), plus a few lines in `DataSourcesView`,
`WorkoutDetailView`, the two app entry points and `Appearance.swift`, so merges should stay easy.
