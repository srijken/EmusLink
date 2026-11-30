import Foundation

// Decoding of the EMUS sentences beyond the summaries: individual cells (BV2, BT4, BB2),
// the status (ST1), the events log (LG1) and the clock (TD1).
// Layouts from the Emus BMS Serial Protocol v2.0.12; ST1 and LG1 checked against the logs of
// 22 November 2026 (firmware 2.9.2). BV2, BT4 and BB2 only arrive on request.

/// The values of the individual cells, by cell number (0-based, as the BMS counts them).
/// Every group sentence fills in up to 8 cells; cells keep their last value when a sentence is lost.
struct CellDetail: Equatable {
    var voltages: [Double?] = []        // V    (BV2: 2.00 V + n × 0.01 V)
    /// °C (BT2: n − 100): measured on the cell module boards. With cell group modules every cell of a
    /// module reports the same value (in the car: 6 modules of 16 cells).
    var moduleTemperatures: [Double?] = []
    /// °C (BT4: n − 100): the temperature sensors on the cells, by the cell they are attached to.
    /// Only the positions with a sensor input have a value; in the car the first 4 cells of every module.
    var temperatures: [Double?] = []
    /// Cells whose sensor input gives no reading (BT4 0x00, while 0xFF means no input at all).
    var silentSensors: Set<Int> = []
    var balancing: [Double?] = []       // % of the maximum balancing current (BB2: n × 100 / 255)
    var voltagesUpdated: Date?
    /// When each group of 8 voltages (by its first cell) last arrived.
    var voltageGroups: [Int: Date] = [:]
    var moduleTemperaturesUpdated: Date?
    var temperaturesUpdated: Date?
    var balancingUpdated: Date?

    /// Upper bound for a cell number: protects against a corrupt sentence that passed the CRC.
    static let maxCells = 512

    var isEmpty: Bool { voltages.isEmpty && moduleTemperatures.isEmpty && temperatures.isEmpty && balancing.isEmpty }

    /// The sensor positions (cells), in order: those with a reading and those whose input gives none.
    var sensorCells: [Int] {
        temperatures.indices.filter { temperatures[$0] != nil || silentSensors.contains($0) }
    }

    /// `BV2,00,0008,08,878782807D7F7F7D` → the first cell number and the raw bytes.
    /// Nil for an empty sentence (`BV2,,,,,,`, no communication with the cells) or a malformed one.
    static func group(_ f: [String]) -> (first: Int, bytes: [Int])? {
        guard f.count >= 5, let first = Int(f[2], radix: 16), let size = Int(f[3], radix: 16),
              size > 0, size <= 8, first + size <= maxCells else { return nil }
        let text = Array(f[4].utf8)
        guard text.count == size * 2 else { return nil }
        var bytes: [Int] = []
        for i in 0..<size {
            guard let b = Int(String(decoding: text[(i * 2)..<(i * 2 + 2)], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(b)
        }
        return (first, bytes)
    }

    /// BT2/BT4 byte to °C. 0x00 (−100 °C) and 0xFF (155 °C) are no measurement: in the car (29 November
    /// 2026) BT4 had `6464646400FFFFFF` and `FFFFFFFFFFFFFFFF` for every 16 cells.
    static func temperature(_ raw: Int) -> Double? {
        raw == 0x00 || raw == 0xFF ? nil : Double(raw) - 100
    }

    /// Processes a BV2, BT2, BT4 or BB2 sentence. Returns false for other sentences or an unusable group.
    @discardableResult
    mutating func apply(_ f: [String], now: Date) -> Bool {
        guard let id = f.first, ["BV2", "BT2", "BT4", "BB2"].contains(id), let group = Self.group(f) else { return false }
        let (first, bytes) = group
        func put(_ values: inout [Double?], _ convert: (Int) -> Double?) {
            if values.count < first + bytes.count {
                values += Array(repeating: nil, count: first + bytes.count - values.count)
            }
            for (i, b) in bytes.enumerated() { values[first + i] = convert(b) }
        }
        switch id {
        case "BV2":
            put(&voltages) { 2.0 + Double($0) / 100 }
            voltagesUpdated = now
            voltageGroups[first] = now
        case "BT2":
            put(&moduleTemperatures, Self.temperature)
            moduleTemperaturesUpdated = now
        case "BT4":
            put(&temperatures, Self.temperature)
            for (i, b) in bytes.enumerated() {
                if b == 0x00 { silentSensors.insert(first + i) } else { silentSensors.remove(first + i) }
            }
            temperaturesUpdated = now
        default:
            put(&balancing) { Double($0) * 100 / 255 }
            balancingUpdated = now
        }
        return true
    }

    /// Keeps the arrays at the number of cells the BMS reports (after a change of configuration).
    mutating func trim(to count: Int) {
        guard count > 0 else { return }
        if voltages.count > count { voltages.removeLast(voltages.count - count) }
        voltageGroups = voltageGroups.filter { $0.key < count }
        if moduleTemperatures.count > count { moduleTemperatures.removeLast(moduleTemperatures.count - count) }
        if temperatures.count > count { temperatures.removeLast(temperatures.count - count) }
        silentSensors = silentSensors.filter { $0 < count }
        if balancing.count > count { balancing.removeLast(balancing.count - count) }
    }

    /// When every cell has a voltage and all groups of 8 arrived within `window` seconds of each other
    /// (one answer to a BV2 request): the time of the oldest group. Otherwise nil, so a set that mixes
    /// fresh groups with older ones is not compared.
    func completeVoltageSet(window: TimeInterval = 2) -> Date? {
        guard !voltages.isEmpty, !voltages.contains(where: { $0 == nil }) else { return nil }
        let groups = (voltages.count + 7) / 8
        let times = (0..<groups).compactMap { voltageGroups[$0 * 8] }
        guard times.count == groups, let oldest = times.min(), let newest = times.max(),
              newest.timeIntervalSince(oldest) <= window else { return nil }
        return oldest
    }

    /// The known cell with the lowest / highest value.
    static func lowest(_ values: [Double?]) -> (cell: Int, value: Double)? {
        values.enumerated().compactMap { i, v in v.map { (i, $0) } }.min { $0.1 < $1.1 }
    }

    static func highest(_ values: [Double?]) -> (cell: Int, value: Double)? {
        values.enumerated().compactMap { i, v in v.map { (i, $0) } }.max { $0.1 < $1.1 }
    }

    static func average(_ values: [Double?]) -> Double? {
        let known = values.compactMap { $0 }
        return known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
    }

    /// The middle value of the known cells. Unlike the average it is not pulled along by one bad cell,
    /// and with the BMS's steps of 10 mV most cells are then exactly 0 or ±10 mV from it.
    static func median(_ values: [Double?]) -> Double? {
        let known = values.compactMap { $0 }.sorted()
        guard !known.isEmpty else { return nil }
        let mid = known.count / 2
        return known.count % 2 == 1 ? known[mid] : (known[mid - 1] + known[mid]) / 2
    }

    /// How far each cell is from the median of all known cells, in mV.
    static func deviationsMv(_ voltages: [Double?]) -> [Double?] {
        guard let median = median(voltages) else { return voltages.map { _ in nil } }
        // Rounded to whole mV: 3.89 − 3.88 is 10.000000000000009 mV in floating point.
        return voltages.map { $0.map { (($0 - median) * 1000).rounded() } }
    }

    /// The cells that are more than `thresholdMv` from the median, furthest first.
    static func outliers(_ voltages: [Double?], thresholdMv: Double = 20) -> [(cell: Int, deviationMv: Double)] {
        deviationsMv(voltages).enumerated()
            .compactMap { i, d in d.flatMap { abs($0) > thresholdMv ? (i, $0) : nil } }
            .sorted { abs($0.1) > abs($1.1) }
    }
}

/// The ST1 sentence: what the BMS itself thinks of the battery.
/// `ST1,00,00,0000,000089E5,27,0000,00,01005004,0000,00000000,00000000,00000000`
/// (firmware 2.9.2 appends fields the documentation does not describe; they are ignored).
struct BMSStatus: Equatable {
    var stage: Int                      // charging stage, see `stageText`
    var lastError: Int                  // last charging error, see `errorText`
    var stageDuration: TimeInterval     // s
    var validity: UInt32                // which values the BMS has (bit 0: cell voltages, …)
    var protection: UInt32              // protection flags (bit 10 is "charger connected", not a fault)
    var powerReduction: UInt32          // warning (power reduction) flags
    var pins: UInt32                    // pin functions

    init?(_ f: [String]) {
        guard f.first == "ST1", f.count >= 9,
              let stage = Int(f[1], radix: 16), let error = Int(f[2], radix: 16),
              let duration = UInt32(f[4], radix: 16), let validity = UInt32(f[5], radix: 16),
              let protection = UInt32(f[6], radix: 16), let reduction = UInt32(f[7], radix: 16),
              let pins = UInt32(f[8], radix: 16) else { return nil }
        self.stage = stage
        self.lastError = error
        self.stageDuration = TimeInterval(duration)
        self.validity = validity
        self.protection = protection
        self.powerReduction = reduction
        self.pins = pins
    }

    static let chargerConnectedBit = 10

    /// Protection bits that mean something is wrong (everything but "charger connected").
    static let protectionBits = [0, 1, 2, 3, 4, 5, 6, 11, 12, 13]
    static let powerReductionBits = [0, 1, 2, 5]

    var chargerConnected: Bool { protection & (1 << Self.chargerConnectedBit) != 0 }
    var cellVoltagesValid: Bool { validity & 1 != 0 }
    var activeProtections: [Int] { Self.protectionBits.filter { protection & (1 << $0) != 0 } }
    var activePowerReductions: [Int] { Self.powerReductionBits.filter { powerReduction & (1 << $0) != 0 } }
    var hasAlert: Bool { !activeProtections.isEmpty || !activePowerReductions.isEmpty }

    static func protectionText(_ bit: Int) -> String {
        switch bit {
        case 0: String(localized: "Cell under-voltage")
        case 1: String(localized: "Cell over-voltage")
        case 2: String(localized: "Discharge over-current")
        case 3: String(localized: "Charge over-current")
        case 4: String(localized: "Cell module overheat")
        case 5: String(localized: "Leakage")
        case 6: String(localized: "No cell communication")
        case 11: String(localized: "Cell overheat")
        case 12: String(localized: "No current sensor")
        case 13: String(localized: "Pack under-voltage")
        default: String(localized: "Protection \(bit)")
        }
    }

    static func powerReductionText(_ bit: Int) -> String {
        switch bit {
        case 0: String(localized: "Low voltage")
        case 1: String(localized: "High current")
        case 2: String(localized: "High cell module temperature")
        case 5: String(localized: "High cell temperature")
        default: String(localized: "Warning \(bit)")
        }
    }

    static func stageText(_ stage: Int) -> String {
        switch stage {
        case 0: String(localized: "Charger disconnected")
        case 1: String(localized: "Pre-heating")
        case 2: String(localized: "Pre-charging")
        case 3: String(localized: "Main charging")
        case 4: String(localized: "Balancing")
        case 5: String(localized: "Charging finished")
        case 6: String(localized: "Charging error")
        default: String(localized: "Stage \(stage)")
        }
    }

    /// Nil for 0 (no error).
    static func errorText(_ code: Int) -> String? {
        switch code {
        case 0: nil
        case 1, 2: String(localized: "No cell communication, cannot charge")
        case 3: String(localized: "Maximum charging stage duration expired")
        case 4: String(localized: "Cell communication lost while charging")
        case 5: String(localized: "Cannot set the balancing threshold")
        case 6: String(localized: "Cell or cell module temperature too high")
        case 7: String(localized: "Cell communication lost while pre-heating")
        case 8: String(localized: "Number of cells mismatch")
        case 9: String(localized: "Cell over-voltage")
        case 10: String(localized: "Cell protection event")
        default: String(localized: "Charging error \(code)")
        }
    }
}

/// Decides when a protection or power reduction is worth a notification:
/// when a flag turns on, and again only after it has been off.
struct StatusAlerts {
    private(set) var protections: Set<Int> = []
    private(set) var reductions: Set<Int> = []

    /// Returns the texts of the flags that just turned on (empty when nothing new).
    mutating func update(_ status: BMSStatus) -> [String] {
        let p = Set(status.activeProtections), r = Set(status.activePowerReductions)
        let new = p.subtracting(protections).sorted().map(BMSStatus.protectionText)
                + r.subtracting(reductions).sorted().map(BMSStatus.powerReductionText)
        protections = p
        reductions = r
        return new
    }
}

/// One entry of the BMS's events log (LG1).
struct BMSEvent: Equatable, Identifiable {
    var sequence: Int       // 0 = most recent
    var code: Int
    var bmsTime: Date?      // as the BMS clock says; see `BMSSnapshot.clockOffset`
    var id: Int { sequence }

    /// `LG1,00,17,004800,329599CD` (sequence, event, parameter, seconds since 1 January 2000 on the BMS clock).
    /// The BMS clock has no time zone: it is read as local time.
    init?(_ f: [String], calendar: Calendar = .current) {
        guard f.first == "LG1", f.count >= 5,
              let sequence = Int(f[1], radix: 16), let code = Int(f[2], radix: 16) else { return nil }
        self.sequence = sequence
        self.code = code
        if let seconds = UInt32(f[4], radix: 16), seconds != 0xFFFF_FFFF,
           let base = calendar.date(from: DateComponents(year: 2000, month: 1, day: 1)) {
            bmsTime = base.addingTimeInterval(TimeInterval(seconds))
        }
    }

    var isWarning: Bool { [2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 29, 42, 44].contains(code) }

    var text: String { Self.text(code) }

    static func text(_ code: Int) -> String {
        switch code {
        case 1: String(localized: "BMS started")
        case 2: String(localized: "Lost communication to cells")
        case 3: String(localized: "Communication to cells established")
        case 4: String(localized: "Cell voltage critically low")
        case 5: String(localized: "Critically low voltage recovered")
        case 6: String(localized: "Cell voltage critically high")
        case 7: String(localized: "Critically high voltage recovered")
        case 8: String(localized: "Discharge current critically high")
        case 9: String(localized: "Critically high discharge current recovered")
        case 10: String(localized: "Charge current critically high")
        case 11: String(localized: "Critically high charge current recovered")
        case 12: String(localized: "Cell module temperature critically high")
        case 13: String(localized: "Critically high cell module temperature recovered")
        case 14: String(localized: "Leakage detected")
        case 15: String(localized: "Leakage recovered")
        case 16: String(localized: "Low voltage, reducing power")
        case 17: String(localized: "Power reduction for low voltage ended")
        case 18: String(localized: "High current, reducing power")
        case 19: String(localized: "Power reduction for high current ended")
        case 20: String(localized: "High cell module temperature, reducing power")
        case 21: String(localized: "Power reduction for cell module temperature ended")
        case 22: String(localized: "Charger connected")
        case 23: String(localized: "Charger disconnected")
        case 24: String(localized: "Pre-heating started")
        case 25: String(localized: "Pre-charging started")
        case 26: String(localized: "Main charging started")
        case 27: String(localized: "Balancing started")
        case 28: String(localized: "Charging finished")
        case 29: String(localized: "Charging error")
        case 30: String(localized: "Retrying charging")
        case 31: String(localized: "Restarting charging")
        case 42: String(localized: "Cell temperature critically high")
        case 43: String(localized: "Critically high cell temperature recovered")
        case 44: String(localized: "High cell temperature, reducing power")
        case 45: String(localized: "Power reduction for cell temperature ended")
        default: String(localized: "Event \(code)")
        }
    }
}

extension BMSSnapshot {
    /// `BT4,00,0010,…` → `BT4 0010`; sorts by sentence, then by cell.
    static func rawKey(_ f: [String]) -> String {
        "\(f.first ?? "") \(f.count > 2 && !f[2].isEmpty ? f[2] : "-")"
    }

    /// The raw cell sentences, one per line, sorted.
    var rawCellsText: String {
        rawCells.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
    }

    /// `TD1,2026,11,22,22,05,38,00,0032A0E9`: the BMS clock, read as local time. Nil if malformed.
    static func bmsClock(_ f: [String], calendar: Calendar = .current) -> Date? {
        guard f.first == "TD1", f.count >= 7 else { return nil }
        let n = f[1...6].map { Int($0) }
        guard !n.contains(nil) else { return nil }
        return calendar.date(from: DateComponents(year: n[0], month: n[1], day: n[2],
                                                  hour: n[3], minute: n[4], second: n[5]))
    }

    /// When an event really happened: the BMS time corrected by how far its clock is off.
    func realTime(_ event: BMSEvent) -> Date? {
        event.bmsTime.map { $0.addingTimeInterval(clockOffset ?? 0) }
    }
}
