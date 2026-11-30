import SwiftUI
import StrandDesign
import StrandImport

/// Fork (home screen design A): the intervals.icu training cards under the Sleep · Recovery · Strain hero —
/// race countdown, this week's plan vs done, the latest ride's analysis, and fitness / fatigue / form.
/// Reads the cached `IcuConnection.snapshot`, so it draws instantly and offline; renders a one-line hint
/// when intervals.icu isn't connected, and nothing at all for a card whose data is absent.
struct IcuTrainingDeck: View {
    @ObservedObject private var icu = IcuConnection.shared

    var body: some View {
        if let s = icu.snapshot {
            VStack(spacing: 12) {
                if let race = s.nextRace { raceCard(race) }
                weekCard(s)
                if let ride = s.lastRide { rideCard(ride, intervals: s.lastRideIntervals) }
                if let f = s.fitness { fitnessCard(f, sixWeeksAgo: s.fitness6wAgoCtl) }
            }
        } else if !icu.isConnected {
            card {
                HStack(spacing: 10) {
                    Image(systemName: "chart.xyaxis.line").foregroundStyle(StrandPalette.forkLime)
                    Text("Connect intervals.icu in Data Sources to see your race countdown, weekly plan and ride analysis here.")
                        .font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Race countdown

    private func raceCard(_ race: IcuEvent) -> some View {
        let today = IcuDates.localToday()
        let days = IcuDates.daysBetween(today, race.day) ?? 0
        return card {
            VStack(alignment: .leading, spacing: 6) {
                head("RACE COUNTDOWN")
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(days)").font(StrandFont.number(56, weight: .heavy)).foregroundStyle(StrandPalette.forkLime)
                    Text(days == 1 ? "day" : "days").font(StrandFont.headline).foregroundStyle(StrandPalette.textSecondary)
                }
                Text(race.name).font(StrandFont.headline).foregroundStyle(StrandPalette.textPrimary)
                Text("\(Self.longDate(race.day)) · \(max(days / 7, 0)) weeks · \(Self.raceLabel(race.category))")
                    .font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - This week

    private func weekCard(_ s: IcuSnapshot) -> some View {
        let today = IcuDates.localToday()
        return card {
            VStack(alignment: .leading, spacing: 10) {
                head("THIS WEEK")
                HStack(spacing: 5) {
                    ForEach(s.weekCells, id: \.day) { c in
                        dayCell(c, isToday: c.day == today, isPast: c.day < today)
                    }
                }
                HStack {
                    Text("Done \(Self.hours(s.weekDoneHours)) of \(Self.hours(s.weekPlannedHours))")
                    Spacer()
                    if let f = s.fitness?.form {
                        Text("Form \(Self.signed(f))")
                    }
                }
                .font(StrandFont.caption).foregroundStyle(StrandPalette.textSecondary)
                if s.weekPlannedHours > 0 {
                    progressBar(min(s.weekDoneHours / s.weekPlannedHours, 1), tint: StrandPalette.forkLime)
                }
            }
        }
    }

    private func dayCell(_ c: IcuSnapshot.DayCell, isToday: Bool, isPast: Bool) -> some View {
        let done = c.doneMin != nil
        return VStack(spacing: 3) {
            Text(IcuDates.shortWeekday(c.day).uppercased())
                .font(StrandFont.overline)
                .foregroundStyle(isToday ? StrandPalette.textPrimary : StrandPalette.textTertiary)
            Image(systemName: done ? "checkmark" : (c.isRace ? "flag.checkered" : (c.plannedMin != nil ? "circle" : "minus")))
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(done ? StrandPalette.forkLime
                                 : (isPast && c.plannedMin != nil ? StrandPalette.statusWarning : StrandPalette.textTertiary))
            Text(c.doneMin.map(Self.minutes) ?? c.plannedMin.map(Self.minutes) ?? "–")
                .font(StrandFont.caption).monospacedDigit()
                .foregroundStyle(done ? StrandPalette.textPrimary : StrandPalette.textTertiary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(isToday ? StrandPalette.forkPurpleFill.opacity(0.85) : StrandPalette.surfaceInset.opacity(0.7)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(IcuDates.shortWeekday(c.day)): \(c.plannedName ?? "rest") \(done ? "done" : "")"))
    }

    // MARK: - Last ride

    private func rideCard(_ r: IcuActivity, intervals: [IcuInterval]) -> some View {
        let work = intervals.filter(\.isWork).prefix(6)
        return card {
            VStack(alignment: .leading, spacing: 10) {
                head("LAST RIDE")
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name).font(StrandFont.headline).foregroundStyle(StrandPalette.textPrimary).lineLimit(2)
                    Text("\(Self.longDate(r.day)) · \(Self.sourceLabel(r.source))")
                        .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 10) {
                    stat("Time", r.durationS.map(Self.clock) ?? "–")
                    stat("Distance", r.distanceM.map { String(format: "%.1f km", $0 / 1000) } ?? "–")
                    stat("Load", r.load.map(String.init) ?? "–")
                    stat("NP", r.npWatts.map { "\($0) W" } ?? "–")
                    stat("IF", r.intensityPct.map { String(format: "%.2f", $0 / 100) } ?? "–")
                    stat("Avg HR", r.avgHr.map { "\($0)" } ?? "–")
                    stat("Avg power", r.avgWatts.map { "\($0) W" } ?? "–")
                    stat("Decoupling", r.decouplingPct.map { String(format: "%.1f%%", $0) } ?? "–")
                    stat("Efficiency", r.efficiencyFactor.map { String(format: "%.2f", $0) } ?? "–")
                }
                if !r.powerZoneSecs.isEmpty { zoneBar(r.powerZoneSecs) }
                if !work.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("INTERVALS").font(StrandFont.overline).tracking(1.4).foregroundStyle(StrandPalette.textTertiary)
                        ForEach(Array(work.enumerated()), id: \.offset) { idx, i in
                            HStack {
                                Text(i.label ?? "Interval \(idx + 1)").foregroundStyle(StrandPalette.textPrimary)
                                Spacer()
                                Text(i.movingS.map(Self.clock) ?? "")
                                    .foregroundStyle(StrandPalette.textSecondary)
                                Text((i.npWatts ?? i.avgWatts).map { "\($0) W" } ?? "–")
                                    .foregroundStyle(StrandPalette.forkLime).frame(minWidth: 56, alignment: .trailing)
                                Text(i.avgHr.map { "\($0) bpm" } ?? "")
                                    .foregroundStyle(StrandPalette.textSecondary).frame(minWidth: 62, alignment: .trailing)
                            }
                            .font(StrandFont.caption).monospacedDigit()
                        }
                    }
                }
            }
        }
    }

    private func zoneBar(_ secs: [Int]) -> some View {
        let total = max(secs.reduce(0, +), 1)
        return VStack(alignment: .leading, spacing: 4) {
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(Array(secs.enumerated()), id: \.offset) { idx, s in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Self.zoneTint(idx, count: secs.count))
                            .frame(width: max(CGFloat(s) / CGFloat(total) * (g.size.width - CGFloat(secs.count * 2)), s > 0 ? 2 : 0))
                    }
                }
            }
            .frame(height: 8)
            Text("Time in power zones (Z1 → Z\(secs.count))")
                .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Time in power zones"))
    }

    // MARK: - Fitness

    private func fitnessCard(_ f: IcuWellness, sixWeeksAgo: Double?) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                head("FITNESS")
                HStack(spacing: 8) {
                    tile("Fitness", f.ctl.map { "\(Int($0.rounded()))" } ?? "–",
                         sub: sixWeeksAgo.flatMap { old in f.ctl.map { "\(Self.signed($0 - old)) in 6 wks" } })
                    tile("Fatigue", f.atl.map { "\(Int($0.rounded()))" } ?? "–", sub: nil)
                    tile("Form", f.form.map(Self.signed) ?? "–", sub: f.form.map(Self.formZone),
                         tint: f.form.map { $0 < -30 ? StrandPalette.statusWarning : StrandPalette.forkLime } ?? StrandPalette.forkLime)
                }
                if let ramp = f.rampRate {
                    Text("Ramp rate \(Self.signed(ramp)) per week")
                        .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                }
            }
        }
    }

    // MARK: - Pieces

    private func card<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NoopPanelSurface(cornerRadius: 22))
    }

    private func head(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(StrandPalette.forkPurpleFill).frame(width: 4, height: 14)
            Text(title).font(StrandFont.overline).tracking(1.6).foregroundStyle(StrandPalette.forkPurple)
        }
    }

    private func stat(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(StrandFont.number(17, weight: .bold)).foregroundStyle(StrandPalette.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tile(_ label: LocalizedStringKey, _ value: String, sub: String?, tint: Color = StrandPalette.textPrimary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(StrandFont.number(24, weight: .heavy)).foregroundStyle(tint)
            Text(label).font(StrandFont.caption).foregroundStyle(StrandPalette.textSecondary)
            if let sub { Text(sub).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(StrandPalette.surfaceInset.opacity(0.7)))
    }

    private func progressBar(_ frac: Double, tint: Color) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(StrandPalette.surfaceInset)
                Capsule().fill(tint).frame(width: g.size.width * frac)
            }
        }
        .frame(height: 6)
    }

    // MARK: - Formatting

    static func hours(_ h: Double) -> String { String(format: "%.1f h", h) }
    static func minutes(_ m: Int) -> String { m >= 60 ? String(format: "%d:%02d", m / 60, m % 60) : "\(m)m" }
    static func clock(_ secs: Int) -> String {
        secs >= 3600 ? String(format: "%d:%02d:%02d", secs / 3600, (secs % 3600) / 60, secs % 60)
                     : String(format: "%d:%02d", secs / 60, secs % 60)
    }
    static func signed(_ v: Double) -> String {
        let r = Int(v.rounded())
        return r > 0 ? "+\(r)" : "\(r)"
    }

    /// intervals.icu's form zones (fitness − fatigue).
    static func formZone(_ form: Double) -> String {
        switch form {
        case ..<(-30): return String(localized: "High risk")
        case ..<(-10): return String(localized: "Optimal")
        case ..<5:     return String(localized: "Grey zone")
        case ..<20:    return String(localized: "Fresh")
        default:       return String(localized: "Transition")
        }
    }

    static func raceLabel(_ category: String) -> String {
        switch category {
        case "RACE_A": return String(localized: "A race")
        case "RACE_B": return String(localized: "B race")
        default:       return String(localized: "C race")
        }
    }

    static func sourceLabel(_ s: String?) -> String {
        switch s {
        case "WAHOO": return "Wahoo"
        case "OAUTH_CLIENT": return "Connected app"
        case "GARMIN_CONNECT": return "Garmin"
        case "ZWIFT": return "Zwift"
        case "UPLOAD": return "Upload"
        case "STRAVA": return "Strava"
        default: return s.map { $0.capitalized } ?? "intervals.icu"
        }
    }

    static func zoneTint(_ idx: Int, count: Int) -> Color {
        // Cool → hot across the zones, from the design system's data ramp.
        let ramp: [Color] = [StrandPalette.textTertiary, StrandPalette.metricCyan, StrandPalette.forkLime,
                             StrandPalette.statusWarning, StrandPalette.effortColor, StrandPalette.forkPurpleFill,
                             StrandPalette.forkPurple]
        return ramp[min(idx, ramp.count - 1)]
    }

    static func longDate(_ day: String) -> String {
        guard let d = IcuDates.day(day) else { return day }
        let f = DateFormatter()
        f.locale = Locale.current
        f.timeZone = TimeZone(identifier: "UTC")
        f.setLocalizedDateFormatFromTemplate("EEE d MMM yyyy")
        return f.string(from: d)
    }
}
