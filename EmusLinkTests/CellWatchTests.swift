import XCTest
@testable import EmusLink

final class CellWatchTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var calendar = Calendar(identifier: .gregorian)
    private var watch: CellWatch!
    /// Wednesday 25 November 2026, 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_795_608_000)

    override func setUp() {
        suite = "EmusLinkTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        watch = CellWatch(defaults: defaults, calendar: calendar)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// 96 cells at `level` V; `weak` (0-based) is `offsetMv` lower.
    private func cells(_ level: Double = 4.08, weak: Int = 77, offsetMv: Double = -70) -> [Double?] {
        (0..<96).map { $0 == weak ? level + offsetMv / 1000 : level }
    }

    private func at(_ minutes: Double) -> Date { now.addingTimeInterval(minutes * 60) }

    // MARK: - Full charge

    func testFirstFullMeasurementBecomesTheBaseline() {
        let alerts = watch.addVoltages(cells(), current: 0, soc: 96, at: now)
        XCTAssertTrue(alerts.isEmpty, "70 mV: a measurement, no warning")
        let s = watch.summary(now: now)
        XCTAssertEqual(s.baseline?.cell, 77)
        XCTAssertEqual(s.baseline?.value ?? 0, -70, accuracy: 0.5)
        XCTAssertEqual(s.latest[.full]?.level, .info)
        XCTAssertEqual(s.recentLevel, .info)
    }

    func testFullChargeWarnsAbove100mV() {
        let alerts = watch.addVoltages(cells(offsetMv: -110), current: 1, soc: 95, at: now)
        XCTAssertEqual(alerts.map(\.kind), [.full])
        XCTAssertEqual(alerts.first?.level, .watch)
    }

    func testFullChargeWarnsWhenItGrowsFromTheBaseline() {
        watch.addVoltages(cells(offsetMv: -60), current: 0, soc: 96, at: now)
        let tomorrow = now.addingTimeInterval(86_400)
        XCTAssertTrue(watch.addVoltages(cells(offsetMv: -80), current: 0, soc: 96, at: tomorrow).isEmpty)
        let later = now.addingTimeInterval(2 * 86_400)
        XCTAssertEqual(watch.addVoltages(cells(offsetMv: -90), current: 0, soc: 96, at: later).first?.level, .watch,
                       "30 mV more than the baseline")
    }

    func testNoFullMeasurementWhileDrivingOrBelow90() {
        watch.addVoltages(cells(), current: -40, soc: 96, at: now)
        watch.addVoltages(cells(), current: 0, soc: 80, at: now)
        XCTAssertNil(watch.summary(now: now).latest[.full])
    }

    // MARK: - Under load

    func testSagUnderLoad() {
        watch.addVoltages(cells(offsetMv: -70), current: 0, soc: 60, at: now)              // rest reference
        XCTAssertTrue(watch.addVoltages(cells(3.95, offsetMv: -110), current: -150, soc: 60, at: at(1)).isEmpty,
                      "40 mV more: logged, no warning")
        XCTAssertEqual(watch.summary(now: at(1)).latest[.load]?.value ?? 0, -40, accuracy: 0.5)
        let alerts = watch.addVoltages(cells(3.90, offsetMv: -160), current: -200, soc: 59, at: at(2))
        XCTAssertEqual(alerts.map(\.kind), [.load], "90 mV more than at rest")
        XCTAssertEqual(watch.summary(now: at(2)).entries.filter { $0.kind == .load }.count, 1, "one line per day")
    }

    func testNoSagWithoutARecentRestReference() {
        XCTAssertTrue(watch.addVoltages(cells(3.9, offsetMv: -200), current: -200, soc: 60, at: now).isEmpty)
        watch.addVoltages(cells(), current: 0, soc: 60, at: now)
        XCTAssertTrue(watch.addVoltages(cells(3.9, offsetMv: -200), current: -200, soc: 60,
                                        at: now.addingTimeInterval(13 * 3600)).isEmpty, "reference too old")
    }

    // MARK: - Nearly empty

    func testLowChargeWarnsAbove150mV() {
        XCTAssertTrue(watch.addVoltages(cells(3.40, offsetMv: -120), current: -10, soc: 18, at: now).isEmpty)
        let alerts = watch.addVoltages(cells(3.38, offsetMv: -170), current: -10, soc: 17, at: at(5))
        XCTAssertEqual(alerts.map(\.kind), [.low])
        XCTAssertNil(watch.summary(now: now).latest[.full])
    }

    // MARK: - Parked

    func testDropWhileParkedIsUrgent() {
        watch.addVoltages(cells(offsetMv: -70), current: 0, soc: 70, at: now)
        let morning = now.addingTimeInterval(10 * 3600)
        let alerts = watch.addVoltages(cells(offsetMv: -110), current: 0, soc: 69.5, at: morning)
        XCTAssertEqual(alerts.map(\.kind), [.overnight])
        XCTAssertEqual(alerts.first?.level, .urgent)
        XCTAssertEqual(watch.summary(now: morning).recentLevel, .urgent)
    }

    func testParkedCheckIgnoresCharging() {
        watch.addVoltages(cells(offsetMv: -70), current: 0, soc: 40, at: now)
        let morning = now.addingTimeInterval(10 * 3600)
        XCTAssertTrue(watch.addVoltages(cells(offsetMv: -110), current: 0, soc: 95, at: morning).filter { $0.kind == .overnight }.isEmpty,
                      "charged overnight: the comparison says nothing")
        XCTAssertNil(watch.summary(now: morning).latest[.overnight])
    }

    func testParkedReferenceIsTheFirstRestAfterDriving() {
        watch.addVoltages(cells(offsetMv: -70), current: 0, soc: 70, at: now)
        // Stays connected while parked: rest measurements all night.
        for hour in 1...5 {
            watch.addVoltages(cells(offsetMv: -70), current: 0, soc: 70, at: now.addingTimeInterval(Double(hour) * 3600))
        }
        let alerts = watch.addVoltages(cells(offsetMv: -100), current: 0, soc: 70, at: now.addingTimeInterval(7 * 3600))
        XCTAssertEqual(alerts.first?.kind, .overnight, "compared with the measurement 7 hours ago")
        // Driving resets it.
        watch.addVoltages(cells(3.9), current: -50, soc: 69, at: now.addingTimeInterval(8 * 3600))
        watch.addVoltages(cells(offsetMv: -100), current: 0, soc: 68, at: now.addingTimeInterval(8.5 * 3600))
        XCTAssertEqual(watch.summary(now: now).entries.filter { $0.kind == .overnight }.count, 1)
    }

    // MARK: - Warm module

    func testWarmModuleNeedsTwoReadings() {
        var temps: [Double?] = Array(repeating: 9, count: 96)
        for i in 80..<96 { temps[i] = 16 }
        XCTAssertTrue(watch.addModuleTemperatures(temps, soc: 50, at: now).isEmpty)
        let alerts = watch.addModuleTemperatures(temps, soc: 50, at: at(1))
        XCTAssertEqual(alerts.map(\.kind), [.warmModule])
        XCTAssertEqual(alerts.first?.cell, 80, "the first cell of the module")
        XCTAssertEqual(alerts.first?.level, .urgent)
        temps[80...].indices.forEach { temps[$0] = 13 }              // as in the car: 4 °C warmer is normal
        XCTAssertTrue(watch.addModuleTemperatures(temps, soc: 50, at: at(2)).isEmpty)
    }

    // MARK: - Notifications, BMS alerts, storage

    func testOneNotificationPerKindPerDay() {
        XCTAssertEqual(watch.addVoltages(cells(offsetMv: -120), current: 0, soc: 95, at: now).count, 1)
        XCTAssertEqual(watch.addVoltages(cells(offsetMv: -130), current: 0, soc: 95, at: at(10)).count, 0)
        XCTAssertEqual(watch.summary(now: now).latest[.full]?.value ?? 0, -130, accuracy: 0.5, "the worst is kept")
        XCTAssertEqual(watch.addVoltages(cells(offsetMv: -120), current: 0, soc: 95,
                                         at: now.addingTimeInterval(86_400)).count, 1, "again the next day")
    }

    func testBMSAlertNotesTheLowestCell() {
        watch.addBMSAlert(["Low voltage"], voltages: cells(3.3, offsetMv: -200), soc: 8, at: now)
        let e = try! XCTUnwrap(watch.summary(now: now).latest[.bmsAlert])
        XCTAssertEqual(e.cell, 77)
        XCTAssertEqual(e.note, "Low voltage")
        XCTAssertEqual(e.level, .watch)
    }

    func testSavedAndRestored() {
        watch.addVoltages(cells(), current: 0, soc: 96, at: now)
        watch.flush()
        let again = CellWatch(defaults: defaults, calendar: calendar)
        XCTAssertEqual(again.summary(now: now), watch.summary(now: now))
        again.clear()
        XCTAssertTrue(CellWatch(defaults: defaults, calendar: calendar).summary(now: now).entries.isEmpty)
    }

    func testSetBaseline() {
        watch.addVoltages(cells(offsetMv: -60), current: 0, soc: 96, at: now)
        watch.addVoltages(cells(offsetMv: -70), current: 0, soc: 96, at: now.addingTimeInterval(86_400))
        let latest = try! XCTUnwrap(watch.summary(now: now).latest[.full])
        watch.setBaseline(latest)
        XCTAssertEqual(watch.summary(now: now).baseline, latest)
    }

    func testNotificationTexts() {
        var e = CellWatchEntry(date: now, kind: .load, level: .watch, cell: 77, value: -92, soc: 50)
        let text = try! XCTUnwrap(AlertNotifier.cellWatchText(e))
        XCTAssertTrue(text.title.contains("78"), "cells are numbered from 1")
        XCTAssertTrue(text.body.contains("92"))
        e.level = .info
        XCTAssertNil(AlertNotifier.cellWatchText(e))
        XCTAssertEqual(CellWatchView.valueText(CellWatchEntry(date: now, kind: .full, level: .info, cell: 77,
                                                             value: -70, soc: 96)), "cell 78 · -70 mV · 96 %")
        XCTAssertEqual(CellWatchView.valueText(CellWatchEntry(date: now, kind: .warmModule, level: .urgent, cell: 80,
                                                             value: 7, soc: nil)), "cell 81 · +7 °C")
    }

    // MARK: - Calculations

    func testCompleteVoltageSet() {
        var c = CellDetail()
        XCTAssertNil(c.completeVoltageSet())
        for first in stride(from: 0, to: 16, by: 8) {
            c.apply(["BV2", "00", String(format: "%04X", first), "08", String(repeating: "CC", count: 8)], now: now)
        }
        XCTAssertEqual(c.completeVoltageSet(), now)
        c.apply(["BV2", "00", "0000", "08", String(repeating: "CD", count: 8)], now: at(0.5))
        XCTAssertNil(c.completeVoltageSet(), "a fresh group next to an old one")
    }

    func testDetailRequestSchedule() {
        let t = now
        // Cells screen open: the four take turns every 3 s.
        XCTAssertEqual(BLEManager.detailRequest(now: t, wanted: true, underLoad: false, lastAny: t.addingTimeInterval(-3),
                                                last: [:], rotation: "BB2"), "BB2")
        XCTAssertNil(BLEManager.detailRequest(now: t, wanted: true, underLoad: false, lastAny: t.addingTimeInterval(-1),
                                              last: [:], rotation: "BB2"))
        // Screen closed: voltages every 20 s, every 3 s under load; module temperatures every minute.
        let recent: [String: Date] = ["BV2": t.addingTimeInterval(-5), "BT2": t.addingTimeInterval(-10)]
        XCTAssertNil(BLEManager.detailRequest(now: t, wanted: false, underLoad: false, lastAny: t.addingTimeInterval(-5),
                                              last: recent, rotation: "BT4"))
        XCTAssertEqual(BLEManager.detailRequest(now: t, wanted: false, underLoad: true, lastAny: t.addingTimeInterval(-5),
                                                last: recent, rotation: "BT4"), "BV2")
        XCTAssertEqual(BLEManager.detailRequest(now: t, wanted: false, underLoad: false, lastAny: t.addingTimeInterval(-5),
                                                last: ["BV2": t.addingTimeInterval(-5)], rotation: "BT4"), "BT2")
        XCTAssertNil(BLEManager.detailRequest(now: t, wanted: false, underLoad: true, lastAny: t.addingTimeInterval(-0.5),
                                              last: [:], rotation: "BT4"), "one request at a time")
    }
}
