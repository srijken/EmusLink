import Foundation
import CoreLocation

/// The phone's GPS: for speed, consumption per km and the position in ABRP.
/// It only runs while the module is connected (and for a minute after the link drops, so a short
/// interruption while driving does not lose distance): without the module the phone is not in the car.
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    /// How long the GPS keeps running after the Bluetooth link dropped.
    static let linkGrace: TimeInterval = 60

    private let manager = CLLocationManager()
    private let lock = NSLock()
    private var _latest: CLLocation?
    private var linkUp = false              // main thread only
    private var linkLostAt: Date?           // main thread only
    private var graceTimer: Timer?          // main thread only
    private var running = false             // main thread only

    /// On the main thread, for every new location.
    var onLocation: ((CLLocation) -> Void)?
    /// On the main thread, when the GPS stops: the last position is no longer valid.
    var onStop: (() -> Void)?

    /// Safe from any thread. Nil while the GPS is off.
    var latest: CLLocation? { lock.lock(); defer { lock.unlock() }; return _latest }

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "locationEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "locationEnabled"); apply() }
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        apply()
    }

    /// Whether the GPS should run. `linkLostAt` is when the module was last lost, nil if never connected.
    static func shouldRun(enabled: Bool, linkUp: Bool, linkLostAt: Date?, now: Date) -> Bool {
        guard enabled else { return false }
        if linkUp { return true }
        guard let lost = linkLostAt else { return false }
        return now.timeIntervalSince(lost) < linkGrace
    }

    /// On the main thread, whenever the Bluetooth connection changes.
    func setLinkUp(_ up: Bool, now: Date = Date()) {
        guard up != linkUp else { return }
        linkUp = up
        graceTimer?.invalidate()
        graceTimer = nil
        if up {
            linkLostAt = nil
        } else {
            linkLostAt = now
            graceTimer = Timer.scheduledTimer(withTimeInterval: Self.linkGrace + 1, repeats: false) { [weak self] _ in
                self?.apply()
            }
        }
        apply()
    }

    private func apply() {
        // Ask for permission at the first launch, also before the car is connected.
        if enabled, manager.authorizationStatus == .notDetermined {
            manager.requestAlwaysAuthorization()
            return
        }
        guard Self.shouldRun(enabled: enabled, linkUp: linkUp, linkLostAt: linkLostAt, now: Date()) else {
            stop()
            return
        }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = false
            manager.startUpdatingLocation()
            running = true
        default:
            break
        }
    }

    private func stop() {
        manager.stopUpdatingLocation()
        lock.lock(); _latest = nil; lock.unlock()
        if running {
            running = false
            onStop?()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { apply() }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard running else { return }                   // a late update after stopping
        for loc in locations {
            lock.lock(); _latest = loc; lock.unlock()
            onLocation?(loc)
        }
    }
}
