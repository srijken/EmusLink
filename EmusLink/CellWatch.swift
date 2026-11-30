import Foundation

/// One thing the cell watch measured or noticed.
struct CellWatchEntry: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case full           // weakest cell at a high state of charge, at rest
        case load           // the cell that sags most under load, beyond its rest deviation
        case low            // weakest cell at a low state of charge
        case overnight      // the cell that dropped most while parked, relative to the rest
        case warmModule     // a cell module clearly warmer than the rest
        case bmsAlert       // the BMS limited power or protected, with the lowest cell at that moment
    }

    enum Level: String, Codable, Comparable {
        case info           // a measurement
        case watch          // have it checked
        case urgent         // stop and have it checked

        private var rank: Int { switch self { case .info: 0; case .watch: 1; case .urgent: 2 } }
        static func < (a: Level, b: Level) -> Bool { a.rank < b.rank }
    }

    var id = UUID()
    var date: Date
    var kind: Kind
    var level: Level
    var cell: Int?              // 0-based, as the BMS counts
    var value: Double?          // mV from the median (full, low), extra sag or drop in mV, °C above the median
    var soc: Double?
    var note: String?           // the BMS's alert texts
}

/// A set of cell deviations at rest, as the reference for load and parking.
struct RestReference: Codable, Equatable {
    var date: Date
    var deviationsMv: [Double?]
    var soc: Double?
}

/// What the Cell watch screen shows.
struct CellWatchSummary: Equatable {
    var baseline: CellWatchEntry?
    var latest: [CellWatchEntry.Kind: CellWatchEntry] = [:]
    var entries: [CellWatchEntry] = []      // newest first
    /// The most serious level of the last 7 days.
    var recentLevel: CellWatchEntry.Level = .info
}

/// Watches the individual cells while driving, so a weak cell is noticed without looking at the screen.
/// Rules of thumb, not hard limits (see the README):
/// - at full charge the weakest cell is more than 100 mV below the median, or 30 mV further than the baseline;
/// - under load a cell sags 80 mV or more beyond its rest deviation (a higher internal resistance);
/// - nearly empty the weakest cell is more than 150 mV below the median (less capacity);
/// - after parking for hours without charging a cell dropped 30 mV or more relative to the rest
///   (self-discharge or a leak: stop);
/// - a cell module is 6 °C or more warmer than the median of the modules, twice in a row (stop).
/// Thread-safe.
final class CellWatch {
    static let restCurrentA = 3.0
    /// Discharge current (A) above which a measurement counts as under load (≈ 30 kW at 370 V).
    static let loadCurrentA = 80.0
    static let fullSoc = 90.0
    static let lowSoc = 20.0
    /// Below this current (A) a low-charge measurement still counts: nearly empty one rarely stands still.
    static let lowCurrentA = 30.0

    static let fullWatchMv = 100.0
    static let fullGrowthMv = 30.0
    static let loadWatchMv = 80.0
    static let loadLogMv = 20.0
    static let lowWatchMv = 150.0
    static let overnightHours = 6.0
    static let overnightUrgentMv = 30.0
    /// A state of charge this much higher after parking means it was charged: no self-discharge check.
    static let chargedSocRise = 1.0
    static let warmUrgentC = 6.0
    /// A rest reference older than this is not used for the sag under load.
    static let restReferenceAge: TimeInterval = 12 * 3600
    static let maxEntries = 400

    private let lock = NSLock()
    private let defaults: UserDefaults
    let calendar: Calendar
    private let storeKey = "cellWatch.v1"

    private var entries: [CellWatchEntry] = []      // newest first
    private var baseline: CellWatchEntry?
    private var rest: RestReference?                // the latest rest measurement: reference for the sag
    /// The first rest measurement since the car last drove or charged: reference for self-discharge,
    /// also when the module stays connected while parked.
    private var parked: RestReference?
    private var parkedChecked = false
    private var notified: [String: String] = [:]    // kind → day of the last notification
    private var warmCount = 0
    private var lastSave = Date.distantPast

    private struct Persisted: Codable {
        var entries: [CellWatchEntry]
        var baseline: CellWatchEntry?
        var rest: RestReference?
        var parked: RestReference?
        var parkedChecked: Bool
        var notified: [String: String]
    }

    init(defaults: UserDefaults = .standard, calendar: Calendar = .current) {
        self.defaults = defaults
        self.calendar = calendar
        load()
    }

    /// Reads the saved state again, for example after a restore from iCloud.
    func reload() {
        lock.lock(); defer { lock.unlock() }
        load()
    }

    // MARK: - Input

    /// A complete set of cell voltages. `current` in A from the BMS (positive = charging).
    /// Returns the entries that deserve a notification.
    @discardableResult
    func addVoltages(_ voltages: [Double?], current: Double?, soc: Double?, at now: Date) -> [CellWatchEntry] {
        let deviations = CellDetail.deviationsMv(voltages)
        guard deviations.contains(where: { $0 != nil }), let current else { return [] }
        lock.lock(); defer { lock.unlock() }
        var alerts: [CellWatchEntry] = []
        let atRest = abs(current) < Self.restCurrentA

        if atRest {
            if parked == nil {
                parked = RestReference(date: now, deviationsMv: deviations, soc: soc)
                parkedChecked = false
            } else if !parkedChecked, let soc, let before = parked,
                      let drop = Self.overnightDrop(before: before, after: deviations, soc: soc, at: now) {
                parkedChecked = true                            // once per time parked
                let level: CellWatchEntry.Level = drop.mv <= -Self.overnightUrgentMv ? .urgent : .info
                record(CellWatchEntry(date: now, kind: .overnight, level: level, cell: drop.cell,
                                      value: drop.mv, soc: soc), &alerts)
            }
            rest = RestReference(date: now, deviationsMv: deviations, soc: soc)

            if let soc, soc >= Self.fullSoc, let weak = Self.weakest(deviations) {
                var level: CellWatchEntry.Level = weak.mv <= -Self.fullWatchMv ? .watch : .info
                if let base = baseline?.value, abs(weak.mv) - abs(base) >= Self.fullGrowthMv { level = .watch }
                let entry = CellWatchEntry(date: now, kind: .full, level: level, cell: weak.cell, value: weak.mv, soc: soc)
                record(entry, &alerts)
                if baseline == nil { baseline = entry }
            }
        }

        if !atRest { parked = nil }                             // driving or charging

        if -current >= Self.loadCurrentA, let reference = rest,
           now.timeIntervalSince(reference.date) <= Self.restReferenceAge,
           let sag = Self.extraSag(load: deviations, rest: reference.deviationsMv), sag.mv <= -Self.loadLogMv {
            let level: CellWatchEntry.Level = sag.mv <= -Self.loadWatchMv ? .watch : .info
            record(CellWatchEntry(date: now, kind: .load, level: level, cell: sag.cell, value: sag.mv, soc: soc), &alerts)
        }

        if let soc, soc <= Self.lowSoc, abs(current) < Self.lowCurrentA, let weak = Self.weakest(deviations) {
            let level: CellWatchEntry.Level = weak.mv <= -Self.lowWatchMv ? .watch : .info
            record(CellWatchEntry(date: now, kind: .low, level: level, cell: weak.cell, value: weak.mv, soc: soc), &alerts)
        }
        saveIfDue(now: now, force: !alerts.isEmpty)
        return alerts
    }

    /// The cell module temperatures (one value per cell). Returns the entries that deserve a notification.
    @discardableResult
    func addModuleTemperatures(_ temperatures: [Double?], soc: Double?, at now: Date) -> [CellWatchEntry] {
        guard let warm = Self.warmest(temperatures) else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard warm.aboveC >= Self.warmUrgentC else { warmCount = 0; return [] }
        warmCount += 1
        guard warmCount >= 2 else { return [] }                 // one odd reading is not enough
        var alerts: [CellWatchEntry] = []
        record(CellWatchEntry(date: now, kind: .warmModule, level: .urgent, cell: warm.cell,
                              value: warm.aboveC, soc: soc), &alerts)
        saveIfDue(now: now, force: true)
        return alerts
    }

    /// The BMS just started protecting or reducing power: note which cell was lowest.
    func addBMSAlert(_ texts: [String], voltages: [Double?], soc: Double?, at now: Date) {
        guard !texts.isEmpty else { return }
        let weak = Self.weakest(CellDetail.deviationsMv(voltages))
        lock.lock(); defer { lock.unlock() }
        var ignored: [CellWatchEntry] = []      // the BMS alert has its own notification
        record(CellWatchEntry(date: now, kind: .bmsAlert, level: .watch, cell: weak?.cell, value: weak?.mv,
                              soc: soc, note: texts.joined(separator: ", ")), &ignored, aggregate: false)
        saveIfDue(now: now, force: true)
    }

    /// Makes the latest full-charge measurement the reference to compare with.
    func setBaseline(_ entry: CellWatchEntry) {
        lock.lock(); defer { lock.unlock() }
        baseline = entry
        saveIfDue(now: Date(), force: true)
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        entries = []; baseline = nil; rest = nil; parked = nil; parkedChecked = false
        notified = [:]; warmCount = 0
        saveIfDue(now: Date(), force: true)
    }

    func flush() {
        lock.lock(); defer { lock.unlock() }
        saveIfDue(now: Date(), force: true)
    }

    // MARK: - Output

    func summary(now: Date = Date()) -> CellWatchSummary {
        lock.lock(); defer { lock.unlock() }
        var s = CellWatchSummary(baseline: baseline, entries: entries)
        for kind in CellWatchEntry.Kind.allCases {
            s.latest[kind] = entries.first { $0.kind == kind }
        }
        let week = now.addingTimeInterval(-7 * 86_400)
        s.recentLevel = entries.filter { $0.date >= week }.map(\.level).max() ?? .info
        return s
    }

    // MARK: - Calculations

    /// The cell furthest below the median.
    static func weakest(_ deviations: [Double?]) -> (cell: Int, mv: Double)? {
        deviations.enumerated().compactMap { i, d in d.map { (i, $0) } }.min { $0.1 < $1.1 }
    }

    /// The cell that is furthest below its own rest deviation under load (negative mV).
    /// The median sags with the whole pack, so only what a cell sags more than the others counts.
    static func extraSag(load: [Double?], rest: [Double?]) -> (cell: Int, mv: Double)? {
        guard load.count == rest.count else { return nil }
        return zip(load, rest).enumerated()
            .compactMap { i, pair in pair.0.flatMap { l in pair.1.map { (i, l - $0) } } }
            .min { $0.1 < $1.1 }
    }

    /// After parking for `overnightHours` without charging: the cell that dropped most relative to the rest.
    static func overnightDrop(before: RestReference, after: [Double?], soc: Double,
                              at now: Date) -> (cell: Int, mv: Double)? {
        guard now.timeIntervalSince(before.date) >= overnightHours * 3600,
              soc - (before.soc ?? soc) <= chargedSocRise else { return nil }
        return extraSag(load: after, rest: before.deviationsMv)
    }

    /// The cell (first of its module) whose module is warmest, and how far above the median of the modules.
    static func warmest(_ temperatures: [Double?]) -> (cell: Int, aboveC: Double)? {
        guard let median = CellDetail.median(temperatures),
              let high = CellDetail.highest(temperatures) else { return nil }
        let first = temperatures.firstIndex { $0 == high.value } ?? high.cell
        return (first, high.value - median)
    }

    // MARK: - Internal (lock held)

    /// Adds an entry. Measurements of the same kind on the same day are combined: the worst one is kept,
    /// so a drive leaves one line per kind. A warning is notified once per kind per day.
    private func record(_ entry: CellWatchEntry, _ alerts: inout [CellWatchEntry], aggregate: Bool = true) {
        let day = dayKey(entry.date)
        if aggregate, let i = entries.firstIndex(where: { $0.kind == entry.kind && dayKey($0.date) == day }) {
            let old = entries[i]
            let worse = entry.level > old.level
                || (entry.level == old.level && Self.severity(entry) > Self.severity(old))
            if worse {
                var replaced = entry
                replaced.id = old.id
                entries[i] = replaced
            }
        } else {
            entries.insert(entry, at: 0)
            if entries.count > Self.maxEntries { entries.removeLast(entries.count - Self.maxEntries) }
        }
        if entry.level > .info, notified[entry.kind.rawValue] != day {
            notified[entry.kind.rawValue] = day
            alerts.append(entry)
        }
    }

    /// How bad a measurement is: further below (mV) or warmer (°C) is worse.
    private static func severity(_ e: CellWatchEntry) -> Double {
        guard let v = e.value else { return 0 }
        return e.kind == .warmModule ? v : -v
    }

    private func dayKey(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func load() {
        guard let data = defaults.data(forKey: storeKey),
              let p = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        entries = p.entries; baseline = p.baseline; rest = p.rest
        parked = p.parked; parkedChecked = p.parkedChecked; notified = p.notified
    }

    /// Writes at most once a minute, unless something was noticed.
    private func saveIfDue(now: Date, force: Bool) {
        guard force || now.timeIntervalSince(lastSave) >= 60 else { return }
        lastSave = now
        let p = Persisted(entries: entries, baseline: baseline, rest: rest, parked: parked,
                          parkedChecked: parkedChecked, notified: notified)
        if let data = try? JSONEncoder().encode(p) { defaults.set(data, forKey: storeKey) }
    }
}
