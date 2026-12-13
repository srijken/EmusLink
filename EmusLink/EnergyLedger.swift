import Foundation

/// The energy of one day, in Wh, measured at the battery.
struct LedgerDay: Codable, Equatable {
    var usedWh = 0.0            // drawn from the battery while connected (driving, heating, standby)
    var regenWh = 0.0           // put back by braking
    var chargedLiveWh = 0.0     // charged with the phone connected (the BMS reports the charger)
    var chargedAwayWh = 0.0     // charged while not connected: the stored charge went up in between
    var lostAwayWh = 0.0        // gone while not connected: driving without the phone, standby losses

    var chargedWh: Double { chargedLiveWh + chargedAwayWh }

    static func + (a: LedgerDay, b: LedgerDay) -> LedgerDay {
        LedgerDay(usedWh: a.usedWh + b.usedWh, regenWh: a.regenWh + b.regenWh,
                  chargedLiveWh: a.chargedLiveWh + b.chargedLiveWh,
                  chargedAwayWh: a.chargedAwayWh + b.chargedAwayWh, lostAwayWh: a.lostAwayWh + b.lostAwayWh)
    }
}

/// A charge (or a loss) the ledger noticed.
struct LedgerEvent: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case chargedLive    // charged with the phone connected
        case chargedAway    // charged while not connected: seen when connecting again
        case lostAway       // less charge when connecting again than when the connection was lost
    }
    var id = UUID()
    var kind: Kind
    var from: Date
    var to: Date
    var wh: Double
    var socBefore: Double?
    var socAfter: Double?
}

/// The stored charge at one moment: the reference to compare with after the connection was lost.
struct LedgerReading: Codable, Equatable {
    var date: Date
    var chargeAh: Double
    var voltage: Double
    var soc: Double?
}

/// A period of the ledger: totals and one bar per month (or per day for a week or a month).
struct LedgerSummary: Equatable {
    struct Bar: Identifiable, Equatable {
        var start: Date
        var usedKWh: Double
        var chargedKWh: Double
        var id: Date { start }
    }
    var total = LedgerDay()
    var bars: [Bar] = []
    var events: [LedgerEvent] = []      // newest first, within the period
    var since: Date?                    // the first day with data
}

/// Keeps over months how much energy was used and how much was charged. Thread-safe.
///
/// While the module is connected the energy is measured directly (∫ U·I dt). Charging mostly happens
/// without the phone in the car, so it is derived from the stored charge the BMS reports (BC1, in Ah):
/// the last value before the connection was lost against the first value after connecting again.
/// More charge means it was charged; less means energy went while nobody was looking (a drive
/// without the phone, standby losses). Ah × the average of the two pack voltages gives the energy.
final class EnergyLedger {
    /// Samples further apart than this (s) are not integrated: the link or the app was away.
    static let maxSampleGap: TimeInterval = 10
    /// Smaller differences in stored charge (Ah) across a disconnection are measurement noise.
    static let minChargeAh = 1.0
    /// A live charging session below this (Wh) is not listed.
    static let minEventWh = 100.0
    static let maxEvents = 500

    private let lock = NSLock()
    private let defaults: UserDefaults
    let calendar: Calendar
    private let storeKey = "energyLedger.v1"

    private var days: [String: LedgerDay] = [:]
    private var events: [LedgerEvent] = []          // newest first
    private var last: LedgerReading?                // the latest reading while connected
    private var awaitingFirstReading = true         // after (re)connecting: compare with `last`
    private var lastSample: Date?
    private var liveSession: (from: Date, wh: Double, soc: Double?)?
    private var lastSave = Date.distantPast

    private struct Persisted: Codable {
        var days: [String: LedgerDay]
        var events: [LedgerEvent]
        var last: LedgerReading?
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

    /// Every CV1 sentence. `watts`: positive = drawn from the battery (ABRP convention).
    /// `charger`: the BMS reports a charger connected (then negative power is charging, not braking).
    func addPower(watts: Double, charger: Bool, soc: Double?, at now: Date) {
        lock.lock(); defer { lock.unlock() }
        defer { lastSample = now }
        guard let previous = lastSample else { return }
        let dt = now.timeIntervalSince(previous)
        guard dt > 0, dt <= Self.maxSampleGap else { return }
        let wh = watts * dt / 3600
        let k = key(now)
        if wh >= 0 {
            days[k, default: LedgerDay()].usedWh += wh
        } else if charger {
            days[k, default: LedgerDay()].chargedLiveWh -= wh
            if liveSession == nil { liveSession = (now, 0, soc) }
            liveSession?.wh -= wh
        } else {
            days[k, default: LedgerDay()].regenWh -= wh
        }
        if !charger { finishLiveSession(at: now, soc: soc) }
        saveIfDue(now: now)
    }

    /// Every BC1 sentence with a known pack voltage: the stored charge.
    func addReading(chargeAh: Double, voltage: Double, soc: Double?, at now: Date) {
        guard chargeAh >= 0, voltage > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let reading = LedgerReading(date: now, chargeAh: chargeAh, voltage: voltage, soc: soc)
        if awaitingFirstReading {
            awaitingFirstReading = false
            if let before = last, let change = Self.awayChange(before: before, after: reading) {
                let k = key(now)
                if change.wh > 0 {
                    days[k, default: LedgerDay()].chargedAwayWh += change.wh
                } else {
                    days[k, default: LedgerDay()].lostAwayWh -= change.wh
                }
                addEvent(LedgerEvent(kind: change.wh > 0 ? .chargedAway : .lostAway, from: before.date, to: now,
                                     wh: abs(change.wh), socBefore: before.soc, socAfter: soc))
                save(now: now)
            }
        }
        last = reading
        saveIfDue(now: now)
    }

    /// On every change of the Bluetooth connection. When it drops the latest reading is saved:
    /// it is the reference for the next connection.
    func connectionChanged(connected: Bool, at now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        if connected {
            awaitingFirstReading = true
        } else {
            lastSample = nil
            finishLiveSession(at: now, soc: last?.soc)
            save(now: now)
        }
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        days = [:]; events = []; liveSession = nil
        save(now: Date())
    }

    func flush() {
        lock.lock(); defer { lock.unlock() }
        save(now: Date())
    }

    // MARK: - Output

    enum Period: String, CaseIterable, Identifiable {
        case week, month, year, all
        var id: String { rawValue }
    }

    func summary(_ period: Period, now: Date = Date()) -> LedgerSummary {
        lock.lock(); defer { lock.unlock() }
        let dated = days.compactMap { k, v in date(k).map { ($0, v) } }.sorted { $0.0 < $1.0 }
        var s = LedgerSummary(since: dated.first?.0)
        let start = Self.start(of: period, now: now, calendar: calendar, first: s.since)
        let inPeriod = dated.filter { $0.0 >= start }
        s.total = inPeriod.reduce(LedgerDay()) { $0 + $1.1 }
        s.events = events.filter { $0.to >= start }

        // Bars per day for a week or month, per month for a year or everything.
        let component: Calendar.Component = period == .week || period == .month ? .day : .month
        var buckets: [Date: LedgerDay] = [:]
        for (d, day) in inPeriod {
            let bucket = calendar.dateInterval(of: component, for: d)?.start ?? d
            buckets[bucket, default: LedgerDay()] = buckets[bucket, default: LedgerDay()] + day
        }
        s.bars = buckets.keys.sorted().map { b in
            LedgerSummary.Bar(start: b, usedKWh: buckets[b]!.usedWh / 1000, chargedKWh: buckets[b]!.chargedWh / 1000)
        }
        return s
    }

    // MARK: - Calculations

    /// The energy (Wh) that came in (positive) or went (negative) while not connected, or nil when the
    /// difference is within the measurement noise.
    static func awayChange(before: LedgerReading, after: LedgerReading) -> (ah: Double, wh: Double)? {
        let ah = after.chargeAh - before.chargeAh
        guard abs(ah) >= minChargeAh else { return nil }
        return (ah, ah * (before.voltage + after.voltage) / 2)
    }

    static func start(of period: Period, now: Date, calendar: Calendar, first: Date?) -> Date {
        let today = calendar.startOfDay(for: now)
        switch period {
        case .week: return calendar.date(byAdding: .day, value: -6, to: today) ?? today
        case .month: return calendar.date(byAdding: .day, value: -29, to: today) ?? today
        case .year: return calendar.date(byAdding: .month, value: -11,
                                         to: calendar.dateInterval(of: .month, for: today)?.start ?? today) ?? today
        case .all: return first ?? today
        }
    }

    // MARK: - Internal (lock held)

    private func finishLiveSession(at now: Date, soc: Double?) {
        guard let session = liveSession else { return }
        liveSession = nil
        guard session.wh >= Self.minEventWh else { return }
        addEvent(LedgerEvent(kind: .chargedLive, from: session.from, to: now, wh: session.wh,
                             socBefore: session.soc, socAfter: soc))
    }

    private func addEvent(_ event: LedgerEvent) {
        events.insert(event, at: 0)
        if events.count > Self.maxEvents { events.removeLast(events.count - Self.maxEvents) }
    }

    private func key(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func date(_ key: String) -> Date? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    private func load() {
        guard let data = defaults.data(forKey: storeKey),
              let p = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        days = p.days; events = p.events; last = p.last
    }

    private func saveIfDue(now: Date) {
        if now.timeIntervalSince(lastSave) >= 30 { save(now: now) }
    }

    private func save(now: Date) {
        lastSave = now
        let p = Persisted(days: days, events: events, last: last)
        if let data = try? JSONEncoder().encode(p) { defaults.set(data, forKey: storeKey) }
    }
}
