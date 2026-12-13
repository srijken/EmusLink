import Foundation
import CoreLocation

/// Ties everything together. Exists once and is created on every launch,
/// also when iOS launches the app in the background for Bluetooth (there is no UI then).
final class AppModel {
    /// The backup is restored first: the components below read their saved state when they are created.
    static let shared: AppModel = {
        let backup = CloudBackup()
        backup.restoreIfNeeded()
        return AppModel(backup: backup)
    }()

    let backup: CloudBackup

    let store = LiveStore()
    let ble = BLEManager()
    let abrp = ABRPClient()
    let location = LocationProvider()
    let energy = EnergyTracker()
    let speedProfile = SpeedProfile()
    let daily = DailyDistance()
    let health = BatteryHealth()
    let cellWatch = CellWatch()
    let ledger = EnergyLedger()
    let temperature = TemperatureMonitor()
    let liveActivity = LiveActivityController()
    private var activityTimer: Timer?

    private var lastEnergyPublish = Date.distantPast
    private var lastHealthPublish = Date.distantPast
    private var lastBackup = Date()
    private var demoTimer: DispatchSourceTimer?
    private var statusAlerts = StatusAlerts()    // only on the Bluetooth queue
    private var lastCellSet = Date.distantPast      // only on the Bluetooth queue

    private init(backup: CloudBackup) {
        self.backup = backup
        ble.store = store
        abrp.store = store

        // The GPS only runs while the module is connected: without it the phone is not in the car.
        ble.onConnection = { [location, liveActivity, ledger] state in
            location.setLinkUp(state == .connected)
            liveActivity.connectionChanged(state)
            ledger.connectionChanged(connected: state == .connected)
        }
        location.onStop = { [store] in store.location = nil }

        location.onLocation = { [energy, daily, store] loc in
            let km = energy.addLocation(loc)
            daily.add(km: km, at: loc.timestamp)
            store.location = loc
        }

        ble.onSentence = { [weak self] snap, id in
            self?.handle(snap, id: id)
        }

        #if targetEnvironment(simulator)
        startDemo()            // no Bluetooth in the simulator: demo data, handy for CarPlay
        #else
        ble.start()
        #endif

        store.energy = energy.summary()
        store.abrpPending = abrp.queue.count
        refreshInsights()

        // Also runs in the background while Bluetooth or GPS keeps the app alive.
        activityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.liveActivity.tick(store: self.store)
        }

        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.ble.queue.async { self?.cloudChanged() }
        }
    }

    /// On the Bluetooth queue, after every valid sentence.
    private func handle(_ snap: BMSSnapshot, id: String) {
        if id == "CV1", let v = snap.packVoltage, let i = snap.current {
            if let sample = energy.addPower(watts: -(v * i), charging: snap.isCharging) {
                speedProfile.add(sample)
            }
            ledger.addPower(watts: -(v * i), charger: snap.status?.chargerConnected ?? false, soc: snap.soc, at: Date())
        }
        if id == "BC1", let ah = snap.chargeAh, let v = snap.packVoltage {
            ledger.addReading(chargeAh: ah, voltage: v, soc: snap.soc, at: Date())
        }
        abrp.maybeSend(snap, location: location.latest)
        if id == "ST1", let status = snap.status {
            let new = statusAlerts.update(status)
            AlertNotifier.bms(status, new: new)
            if !new.isEmpty {
                cellWatch.addBMSAlert(new, voltages: snap.cells.voltages, soc: snap.soc, at: Date())
                publishCellWatch()
            }
        }

        let now = Date()
        recordHealth(snap, id: id, now: now)
        watchCells(snap, id: id, now: now)
        if now.timeIntervalSince(lastBackup) >= 300 {
            lastBackup = now
            backup.backUp(now: now)
        }

        if now.timeIntervalSince(lastEnergyPublish) >= 1 {
            lastEnergyPublish = now
            let summary = energy.summary()
            let speeds = speedProfile.summary()
            let week = daily.plan(now: now)
            let today = daily.km(on: now)
            DispatchQueue.main.async { [store] in
                store.energy = summary
                store.speedProfile = speeds
                store.week = week
                store.todayKm = today
            }
        }
    }

    // MARK: - iCloud backup

    /// On the Bluetooth queue: a backup arrived after the components had already loaded.
    private func cloudChanged() {
        guard !backup.cloudChanged().isEmpty else { return }
        energy.reload()
        speedProfile.reload()
        daily.reload()
        health.reload()
        cellWatch.reload()
        ledger.reload()
        DispatchQueue.main.async { [self] in
            store.energy = energy.summary()
            refreshInsights()
            store.addLog(String(localized: "Restored from iCloud"))
        }
    }

    /// When the app goes to the background.
    func saveAll() {
        health.flush()
        cellWatch.flush()
        ledger.flush()
        ble.queue.async { [backup] in backup.backUp() }
    }

    // MARK: - Cell watch

    /// On the Bluetooth queue: every complete set of cell voltages, and the module temperatures.
    private func watchCells(_ snap: BMSSnapshot, id: String, now: Date) {
        var alerts: [CellWatchEntry] = []
        switch id {
        case "BV2":
            guard let set = snap.cells.completeVoltageSet(), set > lastCellSet else { return }
            lastCellSet = set
            alerts = cellWatch.addVoltages(snap.cells.voltages, current: snap.current, soc: snap.soc, at: now)
        case "BT2":
            alerts = cellWatch.addModuleTemperatures(snap.cells.moduleTemperatures, soc: snap.soc, at: now)
        default:
            return
        }
        alerts.forEach(AlertNotifier.cellWatch)
        publishCellWatch()
    }

    private func publishCellWatch() {
        let summary = cellWatch.summary()
        DispatchQueue.main.async { [store] in
            if store.cellWatch != summary { store.cellWatch = summary }
        }
    }

    /// From the Cell watch screen (main thread).
    func setCellBaseline(_ entry: CellWatchEntry) {
        cellWatch.setBaseline(entry)
        store.cellWatch = cellWatch.summary()
    }

    func clearCellWatch() {
        cellWatch.clear()
        store.cellWatch = cellWatch.summary()
    }

    // MARK: - Battery health

    /// On the Bluetooth queue: keeps the daily battery values and checks the temperature.
    private func recordHealth(_ snap: BMSSnapshot, id: String, now: Date) {
        switch id {
        case "BC1":
            if let soh = snap.soh { health.addSoh(soh, at: now) }
        case "BV1":
            if let lo = snap.cellMin, let hi = snap.cellMax {
                health.addCells(min: lo, max: hi, current: snap.current, at: now)
            }
        case "BT3":
            if let lo = snap.tempMin, let hi = snap.tempMax {
                health.addTemperatures(min: lo, max: hi, at: now)
                if let state = temperature.update(tempMin: lo, tempMax: hi) {
                    DispatchQueue.main.async { [store] in store.temperatureState = state }
                    AlertNotifier.temperature(state, tempMin: lo, tempMax: hi,
                                              low: temperature.lowLimit, high: temperature.highLimit)
                }
            }
        default:
            return
        }
        if now.timeIntervalSince(lastHealthPublish) >= 30 {
            lastHealthPublish = now
            let summary = health.summary(now: now)
            DispatchQueue.main.async { [store] in store.health = summary }
        }
    }

    /// On the main thread, after a temperature limit changed.
    func temperatureSettingsChanged() {
        let snap = store.snapshot
        guard let lo = snap.tempMin, let hi = snap.tempMax else { return }
        ble.queue.async { [temperature, store] in
            guard let state = temperature.update(tempMin: lo, tempMax: hi) else { return }
            DispatchQueue.main.async { store.temperatureState = state }
        }
    }

    func clearHistory() {
        energy.clearHistory()
        store.energy = energy.summary()
    }

    func resetTrip() {
        energy.resetTrip()
        store.energy = energy.summary()
    }

    // MARK: - Insights

    /// On the main thread, after a setting changed.
    func refreshInsights() {
        let now = Date()
        store.speedProfile = speedProfile.summary()
        store.week = daily.plan(now: now)
        store.todayKm = daily.km(on: now)
        store.health = health.summary(now: now)
        store.cellWatch = cellWatch.summary(now: now)
    }

    func setLearning(_ on: Bool) {
        daily.learningEnabled = on
        refreshInsights()
    }

    func setSetKm(_ km: Double, for weekday: Int) {
        daily.setSetKm(km, for: weekday)
        refreshInsights()
    }

    func clearInsights() {
        speedProfile.clear()
        daily.clear()
        refreshInsights()
    }

    // MARK: - Demo (simulator only)

    private func startDemo() {
        var snap = BMSSnapshot()
        snap.soc = 72; snap.soh = 100; snap.capacityAh = 234
        snap.cellCount = 96; snap.cellMin = 3.86; snap.cellMax = 3.89; snap.cellAvg = 3.88
        snap.tempMin = 14; snap.tempMax = 18; snap.tempAvg = 16
        snap.firmware = "demo"
        seedDemoCells(&snap)
        seedDemoDays()
        seedDemoHealth()
        seedDemoCellWatch()
        seedDemoLedger()
        var t = 0.0
        let timer = DispatchSource.makeTimerSource(queue: ble.queue)
        timer.schedule(deadline: .now(), repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            t += 0.5
            let speed = max(0, 70 + 40 * sin(t / 20))                     // km/h
            let kw = 18 + 25 * sin(t / 7) + (speed - 70) * 0.3             // also negative (regeneration)
            let v = 372.0 - kw * 0.4
            snap.packVoltage = v
            snap.current = -(kw * 1000 / v)
            snap.soc = max(5, (snap.soc ?? 72) - kw * 0.5 / 3600 / 82 * 100)
            snap.lastUpdate = Date()
            self.energy.addDistance(km: speed * 0.5 / 3600, speedKmh: speed)
            self.daily.add(km: speed * 0.5 / 3600, at: Date())
            self.handle(snap, id: "CV1")
            if Int(t * 2) % 10 == 0 {                                        // every 5 s, like the BMS
                for id in ["BC1", "BV1", "BT3"] { self.handle(snap, id: id) }
            }
            let fake = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 52.09, longitude: 5.12),
                                  altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                  course: 0, speed: speed / 3.6, timestamp: Date())
            DispatchQueue.main.async { [store] in
                store.snapshot = snap
                store.connection = .connected
                store.deviceName = "Demo (simulator)"
                store.location = fake
            }
        }
        timer.resume()
        demoTimer = timer
    }

    /// 96 made-up cells with one weak cell, and a short events log.
    private func seedDemoCells(_ snap: inout BMSSnapshot) {
        snap.cells.voltages = (0..<96).map { (i: Int) -> Double? in i == 37 ? 3.83 : 3.87 + Double((i * 7) % 3) / 100 }
        // As in the car: 6 cell group modules of 16 cells, 4 sensors on the first cells of each module,
        // a fifth input without a reading, and one sensor that gives no reading.
        let modules: [Double] = [14, 15, 14, 16, 15, 15]
        snap.cells.moduleTemperatures = (0..<96).map { (i: Int) -> Double? in modules[i / 16] }
        snap.cells.temperatures = (0..<96).map { (i: Int) -> Double? in
            i % 16 < 4 && i != 34 ? modules[i / 16] + 2 + Double(i % 3) : nil
        }
        snap.cells.silentSensors = Set((0..<6).map { (m: Int) -> Int in m * 16 + 4 } + [34])
        snap.cells.moduleTemperaturesUpdated = Date()
        snap.cells.balancing = (0..<96).map { (i: Int) -> Double? in i % 31 == 4 ? 12 : 0 }
        snap.cells.voltagesUpdated = Date()
        snap.cells.temperaturesUpdated = Date()
        snap.cells.balancingUpdated = Date()
        snap.status = BMSStatus(["ST1", "00", "00", "0000", "000089E5", "27", "0000", "00", "01005004"])
        let now = Date()
        let base = Calendar.current.date(from: DateComponents(year: 2000, month: 1, day: 1))!
        let log: [(code: String, ago: TimeInterval)] = [("17", 3_600), ("1B", 4_200), ("1A", 9_000),
                                                         ("16", 9_000), ("17", 90_000), ("16", 120_000)]
        snap.events = log.enumerated().compactMap { (i: Int, e: (code: String, ago: TimeInterval)) -> BMSEvent? in
            let seconds = Int(now.addingTimeInterval(-e.ago).timeIntervalSince(base))
            return BMSEvent(["LG1", String(format: "%02X", i), e.code, "FFFFFF", String(format: "%08X", seconds)])
        }
        snap.eventsUpdated = now
        snap.clockOffset = 0
    }

    /// Five weeks of made-up days, so the weekly table shows something in the simulator.
    private func seedDemoDays() {
        guard daily.isEmpty else { return }
        let usual: [Double] = [30, 120, 40, 40, 35, 25, 80]          // Sunday … Saturday
        for back in 1...35 {
            guard let day = daily.calendar.date(byAdding: .day, value: -back, to: Date()) else { continue }
            let weekday = daily.calendar.component(.weekday, from: day)
            let km = back % 9 == 0 ? 0 : usual[weekday - 1] + Double((back * 37) % 23) - 8
            daily.add(km: km, at: day)
        }
    }

    /// Two months of made-up battery days: a slowly dropping SoH and a slowly growing cell spread.
    private func seedDemoHealth() {
        guard health.isEmpty else { return }
        for back in stride(from: 60, through: 1, by: -1) {
            guard let day = health.calendar.date(byAdding: .day, value: -back, to: Date()) else { continue }
            let age = Double(60 - back)
            health.addSoh(98.6 - age * 0.01, at: day)
            let spread = 0.02 + Double((back * 7) % 3) * 0.01 + (age > 45 ? 0.01 : 0)
            for _ in 0..<10 { health.addCells(min: 3.86, max: 3.86 + spread, current: 0, at: day) }
            health.addCells(min: 3.80, max: 3.80 + spread + 0.03, current: -80, at: day)
            health.addTemperatures(min: 6 + Double(back % 5), max: 14 + Double(back % 7), at: day)
        }
    }

    /// Three weeks of made-up drives with a slowly weakening cell 38, so the Cell watch screen shows something.
    private func seedDemoCellWatch() {
        guard cellWatch.summary().entries.isEmpty else { return }
        func cells(_ level: Double, weakMv: Double) -> [Double?] {
            (0..<96).map { $0 == 37 ? level + weakMv / 1000 : level }
        }
        for back in stride(from: 21, through: 1, by: -1) {
            guard let day = cellWatch.calendar.date(byAdding: .day, value: -back, to: Date()) else { continue }
            let weak = -60 - Double(21 - back) * 2.5                      // −60 → −110 mV
            cellWatch.addVoltages(cells(4.08, weakMv: weak), current: 0, soc: 95, at: day)
            cellWatch.addVoltages(cells(3.95, weakMv: weak - 45), current: -160, soc: 90, at: day.addingTimeInterval(600))
        }
    }

    /// Three months of made-up drives and charges, so the Energy screen shows something.
    private func seedDemoLedger() {
        guard ledger.summary(.all).since == nil else { return }
        var ah = 180.0
        for back in stride(from: 90, through: 1, by: -1) {
            guard let day = ledger.calendar.date(byAdding: .day, value: -back, to: Date())?
                .addingTimeInterval(8 * 3600) else { continue }
            ledger.connectionChanged(connected: true, at: day)
            ledger.addReading(chargeAh: ah, voltage: 372, soc: ah / 2.34, at: day)
            let minutes = 15 + (back * 7) % 40
            for s in 0..<(minutes * 6) {                                  // a sample every 10 s
                let watts = 14_000 + Double((s * 37) % 20) * 600 - (s % 9 == 0 ? 25_000 : 0)
                ledger.addPower(watts: watts, charger: false, soc: ah / 2.34, at: day.addingTimeInterval(Double(s) * 10))
            }
            ah -= Double(minutes) * 0.55
            let end = day.addingTimeInterval(Double(minutes) * 60)
            ledger.addReading(chargeAh: ah, voltage: 368, soc: ah / 2.34, at: end)
            ledger.connectionChanged(connected: false, at: end)
            if ah < 110 { ah = 215 }                                      // charged at home that night
        }
    }
}
