import Foundation
import UserNotifications

/// Local notifications (also shown on CarPlay once the user allows that).
enum AlertNotifier {
    static let temperatureCategory = "temperature"
    static let bmsCategory = "bms"

    /// At launch: ask for permission and show notifications while the app is open too.
    static func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = ForegroundPresenter.shared
        center.setNotificationCategories([
            UNNotificationCategory(identifier: temperatureCategory, actions: [], intentIdentifiers: [],
                                   options: [.allowInCarPlay]),
            UNNotificationCategory(identifier: bmsCategory, actions: [], intentIdentifiers: [],
                                   options: [.allowInCarPlay]),
        ])
        center.requestAuthorization(options: [.alert, .sound, .carPlay]) { _, _ in }
    }

    /// The text of a temperature warning; nil when the temperature is back to normal.
    static func temperatureText(_ state: TemperatureState, tempMin: Double, tempMax: Double,
                                low: Double, high: Double) -> (title: String, body: String)? {
        switch state {
        case .normal:
            return nil
        case .hot:
            return (String(localized: "Battery hot"),
                    String(localized: "Highest battery temperature \(Int(tempMax.rounded())) °C (limit \(Int(high.rounded())) °C)."))
        case .cold:
            return (String(localized: "Battery cold"),
                    String(localized: "Lowest battery temperature \(Int(tempMin.rounded())) °C (limit \(Int(low.rounded())) °C): less power and regeneration."))
        }
    }

    static func temperature(_ state: TemperatureState, tempMin: Double, tempMax: Double, low: Double, high: Double) {
        guard let text = temperatureText(state, tempMin: tempMin, tempMax: tempMax, low: low, high: high) else { return }
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.body = text.body
        content.sound = .default
        content.categoryIdentifier = temperatureCategory
        // The same identifier replaces an earlier temperature warning instead of piling them up.
        let request = UNNotificationRequest(identifier: "temperature", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

extension AlertNotifier {
    /// The text of a BMS protection or power reduction that just turned on.
    static func bmsText(_ status: BMSStatus, new: [String]) -> (title: String, body: String) {
        let title = status.activeProtections.isEmpty ? String(localized: "BMS reduces power")
                                                     : String(localized: "BMS protection active")
        return (title, new.joined(separator: ", "))
    }

    static func bms(_ status: BMSStatus, new: [String]) {
        guard !new.isEmpty else { return }
        let text = bmsText(status, new: new)
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.body = text.body
        content.sound = .default
        content.categoryIdentifier = bmsCategory
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "bms", content: content, trigger: nil))
    }
}

/// Without a delegate iOS does not show notifications while the app is in the foreground.
private final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ForegroundPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

extension AlertNotifier {
    /// The notification for a cell watch warning; nil for a plain measurement.
    static func cellWatchText(_ e: CellWatchEntry) -> (title: String, body: String)? {
        guard e.level > .info else { return nil }
        let cell = (e.cell ?? 0) + 1
        let value = Int(abs(e.value ?? 0).rounded())
        switch e.kind {
        case .full:
            return (String(localized: "Cell \(cell) low at full charge"),
                    String(localized: "\(value) mV below the other cells. Have the battery checked, especially if this keeps growing."))
        case .load:
            return (String(localized: "Cell \(cell) sags under load"),
                    String(localized: "\(value) mV more than the other cells. That points to a higher internal resistance: have it checked."))
        case .low:
            return (String(localized: "Cell \(cell) low when nearly empty"),
                    String(localized: "\(value) mV below the other cells. That points to less capacity: have it checked."))
        case .overnight:
            return (String(localized: "Cell \(cell) dropped while parked"),
                    String(localized: "\(value) mV more than the other cells. That points to self-discharge or a leak: stop driving and have it checked."))
        case .warmModule:
            return (String(localized: "Cell module warm"),
                    String(localized: "The module with cell \(cell) is \(value) °C warmer than the others. Stop driving and have it checked."))
        case .bmsAlert:
            return nil                      // the BMS alert has its own notification
        }
    }

    static func cellWatch(_ entry: CellWatchEntry) {
        guard let text = cellWatchText(entry) else { return }
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.body = text.body
        content.sound = .default
        content.categoryIdentifier = bmsCategory
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "cellWatch.\(entry.kind.rawValue)",
                                                                     content: content, trigger: nil))
    }
}
