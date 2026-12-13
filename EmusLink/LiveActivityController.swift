import Foundation
import ActivityKit
import UIKit

/// Starts, updates and ends the Live Activity while the module is connected.
/// iOS only lets an app start a Live Activity while it is in the foreground (the app on screen,
/// or its CarPlay screen); after that it can be updated from the background. It ends as soon as the
/// Bluetooth link drops: iOS wakes the app for that, but suspends it again soon after, so waiting
/// would leave the activity on the lock screen. Main thread only.
final class LiveActivityController {
    /// Updates more often than this are throttled by iOS anyway.
    static let updateInterval: TimeInterval = 10
    private let defaults: UserDefaults
    private var activity: Activity<DriveAttributes>?
    private var lastState: DriveAttributes.ContentState?
    private var lastUpdate = Date.distantPast

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // An activity from an earlier run of the app (for example after iOS stopped it).
        activity = Activity<DriveAttributes>.activities.first
    }

    var enabled: Bool {
        get { defaults.object(forKey: "liveActivity.enabled") as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: "liveActivity.enabled")
            if !newValue { end() }
        }
    }

    var isRunning: Bool { activity != nil }

    /// The content of the activity, from what the dashboard shows.
    static func state(snapshot: BMSSnapshot, rangeKm: Double?, whPerKm: Double?, tripKm: Double,
                      temperature: TemperatureState) -> DriveAttributes.ContentState? {
        guard let soc = snapshot.soc else { return nil }
        let warning: DriveAttributes.ContentState.TemperatureWarning? =
            switch temperature {
            case .normal: nil
            case .cold: .cold
            case .hot: .hot
            }
        return DriveAttributes.ContentState(
            soc: (soc * 10).rounded() / 10,
            rangeKm: rangeKm.map { Int($0.rounded()) },
            whPerKm: whPerKm.map { Int($0.rounded()) },
            powerKW: ((snapshot.powerKW ?? 0) * 10).rounded() / 10,
            tripKm: (tripKm * 10).rounded() / 10,
            tempWarning: warning)
    }

    /// An unchanged state is sent again after this long, so the activity is not marked as outdated.
    static let refreshInterval: TimeInterval = 120

    /// Whether a new state is worth an update: always for a warning, else at most every `updateInterval`.
    static func shouldUpdate(from old: DriveAttributes.ContentState?, to new: DriveAttributes.ContentState,
                             since: TimeInterval) -> Bool {
        guard let old else { return true }
        if old == new { return since >= refreshInterval }
        if old.tempWarning != new.tempWarning { return true }
        return since >= updateInterval
    }

    /// Called about once per second with what the screens show.
    func tick(store: LiveStore, now: Date = Date()) {
        guard enabled else { return }
        guard store.connection == .connected else {
            end()                               // also one left over from an earlier run of the app
            return
        }
        guard let state = Self.state(snapshot: store.snapshot, rangeKm: store.rangeKm,
                                     whPerKm: store.planningWhPerKm, tripKm: store.energy.tripKm,
                                     temperature: store.temperatureState) else { return }

        if activity == nil {
            start(state, name: store.deviceName ?? "EmusLink")
        } else if Self.shouldUpdate(from: lastState, to: state, since: now.timeIntervalSince(lastUpdate)) {
            update(state, now: now)
        }
    }

    private func start(_ state: DriveAttributes.ContentState, name: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              UIApplication.shared.applicationState == .active else { return }
        do {
            activity = try Activity.request(attributes: DriveAttributes(moduleName: name),
                                            content: content(state), pushType: nil)
            lastState = state
            lastUpdate = Date()
        } catch {
            AppModel.shared.store.addLog(String(localized: "Live Activity not started: \(error.localizedDescription)"))
        }
    }

    private func update(_ state: DriveAttributes.ContentState, now: Date) {
        guard let activity else { return }
        lastState = state
        lastUpdate = now
        let content = content(state)
        Task { await activity.update(content) }
    }

    /// On the main thread, whenever the Bluetooth connection changes.
    func connectionChanged(_ state: ConnectionState) {
        if Self.shouldEnd(for: state) { end() }
    }

    /// Anything but a working connection ends the activity: searching and connecting included.
    static func shouldEnd(for state: ConnectionState) -> Bool { state != .connected }

    /// Ends every EmusLink activity. Asks iOS for a little time first: the app may be in the background,
    /// woken only because the connection dropped.
    func end() {
        let all = Activity<DriveAttributes>.activities
        activity = nil
        lastState = nil
        guard !all.isEmpty else { return }
        var task: UIBackgroundTaskIdentifier = .invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "liveActivity.end") {
            UIApplication.shared.endBackgroundTask(task)
        }
        let id = task
        Task {
            for a in all { await a.end(nil, dismissalPolicy: .immediate) }
            await MainActor.run { UIApplication.shared.endBackgroundTask(id) }
        }
    }

    private func content(_ state: DriveAttributes.ContentState) -> ActivityContent<DriveAttributes.ContentState> {
        // Marked as outdated when no update came for a few minutes (app stopped, phone out of the car).
        ActivityContent(state: state, staleDate: Date().addingTimeInterval(300))
    }
}
