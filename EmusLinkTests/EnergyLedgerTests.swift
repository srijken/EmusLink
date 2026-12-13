import XCTest
@testable import EmusLink

final class EnergyLedgerTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var calendar = Calendar(identifier: .gregorian)
    private var ledger: EnergyLedger!
    /// Wednesday 25 November 2026, 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_795_608_000)

    override func setUp() {
        suite = "EmusLinkTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        ledger = EnergyLedger(defaults: defaults, calendar: calendar)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func at(_ s: Double) -> Date { now.addingTimeInterval(s) }

    /// `seconds` of samples every second at `watts`.
    private func power(_ watts: Double, for seconds: Int, from start: Double, charger: Bool = false) {
        for s in 0...seconds { ledger.addPower(watts: watts, charger: charger, soc: 50, at: at(start + Double(s))) }
    }

    func testUseAndRegenWhileConnected() {
        power(36_000, for: 100, from: 0)                      // 36 kW for 100 s = 1 kWh
        power(-18_000, for: 99, from: 101)                    // braking from 100 to 200 s: 0.5 kWh back
        let t = ledger.summary(.week, now: now).total
        XCTAssertEqual(t.usedWh, 1000, accuracy: 0.5)
        XCTAssertEqual(t.regenWh, 500, accuracy: 0.5)
        XCTAssertEqual(t.chargedWh, 0)
    }

    func testGapsAreNotIntegrated() {
        ledger.addPower(watts: 36_000, charger: false, soc: 50, at: now)
        ledger.addPower(watts: 36_000, charger: false, soc: 50, at: at(60))      // the link was away
        XCTAssertEqual(ledger.summary(.week, now: now).total.usedWh, 0)
    }

    func testChargingWithThePhoneConnected() {
        power(-7_200, for: 1000, from: 0, charger: true)                         // 7.2 kW for 1000 s = 2 kWh
        ledger.addPower(watts: 0, charger: false, soc: 60, at: at(1001))         // charger off
        let s = ledger.summary(.week, now: now)
        XCTAssertEqual(s.total.chargedLiveWh, 2000, accuracy: 1)
        XCTAssertEqual(s.total.regenWh, 0, "not braking")
        XCTAssertEqual(s.events.map(\.kind), [.chargedLive])
        XCTAssertEqual(s.events.first?.wh ?? 0, 2000, accuracy: 1)
    }

    func testChargingWhileNotConnectedIsSeenOnReconnect() {
        ledger.connectionChanged(connected: true, at: now)
        ledger.addReading(chargeAh: 100, voltage: 360, soc: 43, at: now)
        ledger.connectionChanged(connected: false, at: at(60))
        // Next morning: charged overnight.
        ledger.connectionChanged(connected: true, at: at(16 * 3600))
        ledger.addReading(chargeAh: 200, voltage: 380, soc: 85, at: at(16 * 3600))
        let s = ledger.summary(.week, now: at(16 * 3600))
        XCTAssertEqual(s.total.chargedAwayWh, 100 * 370, accuracy: 0.5, "Ah × the average voltage")
        XCTAssertEqual(s.events.first?.kind, .chargedAway)
        XCTAssertEqual(s.events.first?.socBefore, 43)
        XCTAssertEqual(s.events.first?.socAfter, 85)
        // Later readings in the same connection are not compared again.
        ledger.addReading(chargeAh: 150, voltage: 370, soc: 64, at: at(17 * 3600))
        XCTAssertEqual(ledger.summary(.week, now: at(17 * 3600)).events.count, 1)
    }

    func testLossWhileNotConnected() {
        ledger.connectionChanged(connected: true, at: now)
        ledger.addReading(chargeAh: 150, voltage: 370, soc: 64, at: now)
        ledger.connectionChanged(connected: false, at: at(60))
        ledger.connectionChanged(connected: true, at: at(3600))
        ledger.addReading(chargeAh: 140, voltage: 368, soc: 60, at: at(3600))
        let s = ledger.summary(.week, now: at(3600))
        XCTAssertEqual(s.total.lostAwayWh, 10 * 369, accuracy: 0.5)
        XCTAssertEqual(s.total.chargedWh, 0)
        XCTAssertEqual(s.events.first?.kind, .lostAway)
    }

    func testSmallDifferencesAreNoise() {
        XCTAssertNil(EnergyLedger.awayChange(before: LedgerReading(date: now, chargeAh: 100, voltage: 370, soc: nil),
                                             after: LedgerReading(date: at(60), chargeAh: 100.6, voltage: 370, soc: nil)))
    }

    func testTheReferenceSurvivesARestart() {
        ledger.connectionChanged(connected: true, at: now)
        ledger.addReading(chargeAh: 100, voltage: 360, soc: 43, at: now)
        ledger.connectionChanged(connected: false, at: at(60))
        let again = EnergyLedger(defaults: defaults, calendar: calendar)         // the app was stopped
        again.addReading(chargeAh: 120, voltage: 364, soc: 51, at: at(7200))
        XCTAssertEqual(again.summary(.week, now: at(7200)).total.chargedAwayWh, 20 * 362, accuracy: 0.5)
    }

    func testPeriodsAndBars() {
        for back in [0, 3, 20, 100] {
            let day = now.addingTimeInterval(Double(-back) * 86_400)
            for s in 0...10 { ledger.addPower(watts: 36_000, charger: false, soc: 50, at: day.addingTimeInterval(Double(s))) }
        }
        let wh = 36_000.0 * 10 / 3600                                            // 100 Wh per day
        XCTAssertEqual(ledger.summary(.week, now: now).total.usedWh, 2 * wh, accuracy: 0.01)
        XCTAssertEqual(ledger.summary(.month, now: now).total.usedWh, 3 * wh, accuracy: 0.01)
        XCTAssertEqual(ledger.summary(.year, now: now).total.usedWh, 4 * wh, accuracy: 0.01)
        XCTAssertEqual(ledger.summary(.month, now: now).bars.count, 3, "a bar per day")
        XCTAssertEqual(ledger.summary(.all, now: now).bars.count, 2, "a bar per month: August and November")
    }

    func testClear() {
        power(36_000, for: 10, from: 0)
        ledger.clear()
        XCTAssertNil(ledger.summary(.all, now: now).since)
        XCTAssertNil(EnergyLedger(defaults: defaults, calendar: calendar).summary(.all, now: now).since)
    }

    func testTexts() {
        let e = LedgerEvent(kind: .chargedAway, from: now, to: at(3600), wh: 12_400, socBefore: 38, socAfter: 91)
        XCTAssertEqual(EnergyLedgerView.detail(e), "+12.4 kWh · 38 → 91 %")
        XCTAssertEqual(EnergyLedgerView.kWh(123_456), "123 kWh")
        XCTAssertEqual(EnergyLedgerView.kWh(1_234), "1.2 kWh")
    }
}
