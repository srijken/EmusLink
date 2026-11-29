import XCTest
@testable import EmusLink

/// The cells (BV2, BT4, BB2), the status (ST1), the events log (LG1) and the clock (TD1).
/// Example lines from the Emus BMS Serial Protocol v2.0.12 and from the logs of 22 November 2026.
final class BMSDetailTests: XCTestCase {

    private func fields(_ line: String) throws -> [String] {
        try XCTUnwrap(EmusProtocol.validate(line), "CRC: \(line)")
    }

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    // MARK: - Cells

    func testDocumentationExamplesPassTheCRC() throws {
        for line in ["BV2,00,0008,08,878782807D7F7F7D,A8", "BT4,00,0000,08,777A7878787A7878,CF",
                     "BB2,00,0000,08,0000000000000000,45", "BV2,,,,,,,FC", "BT4,,,,,,,3E", "BB2,,,,,,,E4",
                     "LG1,,D7"] {
            _ = try fields(line)
        }
    }

    func testCellVoltagesFillTheirGroup() throws {
        var cells = CellDetail()
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(cells.apply(try fields("BV2,00,0008,08,878782807D7F7F7D,A8"), now: now))
        XCTAssertEqual(cells.voltages.count, 16)
        XCTAssertNil(cells.voltages[0], "cells 0–7 were not in this group")
        XCTAssertEqual(cells.voltages[8]!, 3.35, accuracy: 0.001)     // 0x87 = 135 → 2.00 + 1.35
        XCTAssertEqual(cells.voltages[11]!, 3.28, accuracy: 0.001)    // 0x80
        XCTAssertEqual(cells.voltages[12]!, 3.25, accuracy: 0.001)    // 0x7D
        XCTAssertEqual(cells.voltagesUpdated, now)
    }

    func testCellTemperaturesAndBalancing() throws {
        var cells = CellDetail()
        cells.apply(try fields("BT4,00,0000,08,777A7878787A7878,CF"), now: Date())
        XCTAssertEqual(cells.temperatures.compactMap { $0 }, [19, 22, 20, 20, 20, 22, 20, 20])
        cells.apply(EmusProtocolTestsHelper.fields("BB2,00,0000,02,FF33"), now: Date())
        XCTAssertEqual(cells.balancing[0]!, 100, accuracy: 0.01)
        XCTAssertEqual(cells.balancing[1]!, 20, accuracy: 0.01)
    }

    /// From the car (29 November 2026): 6 cell group modules of 16 cells. BT2 repeats the module's
    /// temperature for every cell; BT4 has 4 sensors on the first cells of a module, then an input
    /// without a reading (0x00) and no inputs (0xFF). In the third module one sensor gives no reading.
    func testModuleTemperaturesAndSensorsFromTheCar() throws {
        var snap = BMSSnapshot()
        snap.cellCount = 96
        for line in ["BT2,00,0000,08,6464646464646464", "BT2,00,0020,08,6363636363636363",
                     "BT4,00,0000,08,6464646400FFFFFF", "BT4,00,0008,08,FFFFFFFFFFFFFFFF",
                     "BT4,00,0020,08,6464006400FFFFFF", "BT4,00,0030,08,6565656500FFFFFF"] {
            XCTAssertNotNil(snap.apply(EmusProtocolTestsHelper.fields(line)), line)
        }
        let cells = snap.cells
        XCTAssertEqual(cells.moduleTemperatures[0], 0)
        XCTAssertEqual(cells.moduleTemperatures[0x20], -1)
        XCTAssertNil(cells.moduleTemperatures[0x10], "not received")
        XCTAssertEqual(cells.sensorCells, [0, 1, 2, 3, 4, 0x20, 0x21, 0x22, 0x23, 0x24, 0x30, 0x31, 0x32, 0x33, 0x34])
        XCTAssertEqual(cells.temperatures[0x30], 1)
        XCTAssertNil(cells.temperatures[0x22])
        XCTAssertEqual(cells.silentSensors, [4, 0x22, 0x24, 0x34])
        XCTAssertEqual(CellDetail.lowest(cells.temperatures)?.value, 0)
        XCTAssertEqual(CellDetail.highest(cells.temperatures)?.value, 1)

        // A sensor that comes back is no longer silent.
        snap.apply(EmusProtocolTestsHelper.fields("BT4,00,0020,08,6464646400FFFFFF"))
        XCTAssertEqual(snap.cells.temperatures[0x22], 0)
        XCTAssertFalse(snap.cells.silentSensors.contains(0x22))
        snap.cellCount = 0x22
        snap.apply(EmusProtocolTestsHelper.fields("BT4,00,0000,08,6464646400FFFFFF"))
        XCTAssertTrue(snap.cells.silentSensors.allSatisfy { $0 < 0x22 }, "trimmed with the cell count")
    }

    /// No communication with the cells: the sentence is empty and the last values stay.
    func testEmptyGroupKeepsLastValues() throws {
        var cells = CellDetail()
        cells.apply(try fields("BV2,00,0008,08,878782807D7F7F7D,A8"), now: Date())
        XCTAssertFalse(cells.apply(try fields("BV2,,,,,,,FC"), now: Date()))
        XCTAssertEqual(cells.voltages[8]!, 3.35, accuracy: 0.001)
    }

    func testMalformedGroupsAreIgnored() {
        XCTAssertNil(CellDetail.group(["BV2", "00", "0000", "08", "8B85"]), "fewer bytes than the size")
        XCTAssertNil(CellDetail.group(["BV2", "00", "0000", "09", "8B858585858685878B"]), "groups are at most 8")
        XCTAssertNil(CellDetail.group(["BV2", "00", "FFFF", "01", "8B"]), "cell number out of range")
        XCTAssertNil(CellDetail.group(["BV2", "00", "0000", "01", "ZZ"]), "not hex")
    }

    func testSnapshotTrimsCellsToTheCellCount() throws {
        var snap = BMSSnapshot()
        snap.cellCount = 10
        XCTAssertEqual(snap.apply(try fields("BV2,00,0008,08,878782807D7F7F7D,A8")), "BV2")
        XCTAssertEqual(snap.cells.voltages.count, 10)
    }

    func testLowestHighestAndOutliers() {
        let v: [Double?] = [3.87, 3.88, nil, 3.83, 3.88, 3.92]
        XCTAssertEqual(CellDetail.lowest(v)?.cell, 3)
        XCTAssertEqual(CellDetail.highest(v)?.cell, 5)
        let average = (3.87 + 3.88 + 3.83 + 3.88 + 3.92) / 5            // 3.876
        XCTAssertEqual(CellDetail.average(v)!, average, accuracy: 0.0001)
        XCTAssertEqual(CellDetail.median(v)!, 3.88, accuracy: 0.0001)
        XCTAssertEqual(CellDetail.median([3.8, nil, 3.9])!, 3.85, accuracy: 0.0001)
        XCTAssertNil(CellDetail.median([nil]))
        XCTAssertNil(CellDetail.deviationsMv(v)[2])
        XCTAssertEqual(CellDetail.deviationsMv(v)[0], -10, "whole mV, so exactly one step of the BMS")
        XCTAssertEqual(CellDetail.deviationsMv([2.0 + 187.0 / 100, 2.0 + 188.0 / 100, 2.0 + 189.0 / 100]), [-10, 0, 10])
        let outliers = CellDetail.outliers(v)
        XCTAssertEqual(outliers.map(\.cell), [3, 5], "furthest first")
        XCTAssertEqual(outliers[0].deviationMv, -50, accuracy: 0.01)
        XCTAssertEqual(outliers[1].deviationMv, 40, accuracy: 0.01)
        XCTAssertTrue(CellDetail.outliers([]).isEmpty)
    }

    func testRawCellSentencesAreKeptPerGroup() throws {
        var snap = BMSSnapshot()
        snap.apply(try fields("BT4,00,0008,08,7878787878787878,2F"))
        snap.apply(try fields("BV2,00,0008,08,878782807D7F7F7D,A8"))
        snap.apply(try fields("BT4,00,0000,08,777A7878787A7878,CF"))
        snap.apply(try fields("BT4,,,,,,,3E"))
        snap.apply(EmusProtocolTestsHelper.fields("BT2,00,0000,08,7778787878787878"))
        XCTAssertEqual(snap.rawCellsText.components(separatedBy: "\n"), [
            "BT2,00,0000,08,7778787878787878",
            "BT4,,,,,,",
            "BT4,00,0000,08,777A7878787A7878",
            "BT4,00,0008,08,7878787878787878",
            "BV2,00,0008,08,878782807D7F7F7D",
        ])
        XCTAssertTrue(snap.cells.balancing.isEmpty)
        XCTAssertEqual(snap.cells.temperatures.count, 16)
        XCTAssertEqual(snap.cells.moduleTemperatures.count, 8, "BT2 fills the module temperatures")
    }

    // MARK: - Status

    func testStatusFromTheLog() throws {
        let f = try fields("ST1,00,00,0000,000089E5,27,0000,00,01005004,0000,00000000,00000000,00000000,E5")
        let status = try XCTUnwrap(BMSStatus(f))
        XCTAssertEqual(status.stage, 0)
        XCTAssertNil(BMSStatus.errorText(status.lastError))
        XCTAssertEqual(status.stageDuration, 0x89E5)
        XCTAssertTrue(status.cellVoltagesValid)
        XCTAssertFalse(status.chargerConnected)
        XCTAssertFalse(status.hasAlert)

        var snap = BMSSnapshot()
        XCTAssertEqual(snap.apply(f), "ST1")
        XCTAssertEqual(snap.status, status)
    }

    func testProtectionFlags() throws {
        // Bits 0 (under-voltage), 6 (no cell communication) and 10 (charger connected, not a fault).
        let status = try XCTUnwrap(BMSStatus(["ST1", "06", "04", "0003", "00000010", "26", "0441", "21", "00000000"]))
        XCTAssertEqual(status.activeProtections, [0, 6])
        XCTAssertEqual(status.activePowerReductions, [0, 5])
        XCTAssertTrue(status.chargerConnected)
        XCTAssertFalse(status.cellVoltagesValid)
        XCTAssertTrue(status.hasAlert)
        XCTAssertNotNil(BMSStatus.errorText(status.lastError))
        XCTAssertEqual(AlertNotifier.bmsText(status, new: ["a"]).title, String(localized: "BMS protection active"))
    }

    func testStatusNeedsAllFields() {
        XCTAssertNil(BMSStatus(["ST1", "00", "00"]))
        XCTAssertNil(BMSStatus(["ST1", "00", "00", "0000", "0", "27", "XYZ", "00", "0"]))
    }

    /// A notification when a flag turns on, not again while it stays on, and again after it was off.
    func testStatusAlertsOnlyOnRisingFlags() throws {
        let ok = try XCTUnwrap(BMSStatus(["ST1", "00", "00", "0000", "0", "27", "0000", "00", "0"]))
        let low = try XCTUnwrap(BMSStatus(["ST1", "00", "00", "0000", "0", "27", "0000", "01", "0"]))
        let lowAndHot = try XCTUnwrap(BMSStatus(["ST1", "00", "00", "0000", "0", "27", "0800", "01", "0"]))
        var alerts = StatusAlerts()
        XCTAssertTrue(alerts.update(ok).isEmpty)
        XCTAssertEqual(alerts.update(low), [BMSStatus.powerReductionText(0)])
        XCTAssertTrue(alerts.update(low).isEmpty)
        XCTAssertEqual(alerts.update(lowAndHot), [BMSStatus.protectionText(11)])
        XCTAssertEqual(AlertNotifier.bmsText(low, new: ["x"]).title, String(localized: "BMS reduces power"))
        XCTAssertTrue(alerts.update(ok).isEmpty)
        XCTAssertEqual(alerts.update(low).count, 1)
    }

    // MARK: - Events log and clock

    func testEventFromTheLog() throws {
        let event = try XCTUnwrap(BMSEvent(try fields("LG1,00,17,004800,329599CD,B3"), calendar: utc))
        XCTAssertEqual(event.sequence, 0)
        XCTAssertEqual(event.code, 23)
        XCTAssertEqual(event.text, String(localized: "Charger disconnected"))
        XCTAssertFalse(event.isWarning)
        let expected = utc.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 12, minute: 17, second: 17))
        XCTAssertEqual(event.bmsTime, expected)
        XCTAssertTrue(BMSEvent(["LG1", "01", "02", "FFFFFF", "00000000"])!.isWarning)
    }

    func testEventsLogIsReplacedByAFreshAnswer() throws {
        var snap = BMSSnapshot()
        for line in ["LG1,00,17,004800,329599CD,B3", "LG1,01,1B,FFFFFF,329527E0,3B", "LG1,02,1A,FFFFFF,3294CD0D,5A"] {
            snap.apply(try fields(line))
        }
        XCTAssertEqual(snap.events.map(\.code), [23, 27, 26])
        snap.apply(try fields("LG1,01,1B,FFFFFF,329527E0,3B"))
        XCTAssertEqual(snap.events.count, 3, "a repeated sentence replaces its entry")
        snap.apply(try fields("LG1,00,17,004800,329599CD,B3"))
        XCTAssertEqual(snap.events.count, 1, "sequence 0 starts a new answer")
        snap.apply(try fields("LG1,,D7"))
        XCTAssertTrue(snap.events.isEmpty)
        XCTAssertNotNil(snap.eventsUpdated)
    }

    /// In the log the BMS clock was ahead of the phone (22:05:38 against 20:57:56).
    func testClockOffsetCorrectsEventTimes() throws {
        let td1 = try fields("TD1,2026,11,22,22,05,38,00,0032A0E9,96")
        // The snapshot reads the BMS clock in the phone's time zone.
        let clock = try XCTUnwrap(BMSSnapshot.bmsClock(td1))
        XCTAssertEqual(clock, Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 22,
                                                                         hour: 22, minute: 5, second: 38)))
        let phone = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 20, minute: 57, second: 56))!
        var snap = BMSSnapshot()
        snap.apply(td1, now: phone)
        let offset = try XCTUnwrap(snap.clockOffset)
        XCTAssertEqual(offset, -(1 * 3600 + 7 * 60 + 42), accuracy: 1)
        let event = BMSEvent(["LG1", "00", "17", "FFFFFF", "00000000"], calendar: utc)!
        XCTAssertEqual(snap.realTime(event), event.bmsTime!.addingTimeInterval(offset))
        XCTAssertNil(BMSSnapshot.bmsClock(["TD1", "2026", "xx", "22", "22", "05", "38"]))
    }

    // MARK: - Requests

    func testDetailRequests() {
        let expected = ["BV2", "BT4", "BB2", "LG1"]
        for id in expected {
            let text = String(decoding: EmusProtocol.request(id), as: UTF8.self)
            XCTAssertNotNil(EmusProtocol.validate(text.trimmingCharacters(in: .newlines)), id)
        }
        XCTAssertEqual(String(decoding: EmusProtocol.request("LG1"), as: UTF8.self), "LG1,?,ED\r\n", "as in the log")
        XCTAssertLessThan(BLEManager.detailInterval(wanted: true), BLEManager.detailInterval(wanted: false))
    }
}

/// Fields of a sentence without a CRC.
enum EmusProtocolTestsHelper {
    static func fields(_ body: String) -> [String] {
        body.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    }
}
