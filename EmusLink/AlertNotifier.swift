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
