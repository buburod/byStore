import ByStoreDomain
import Foundation
#if os(iOS) && canImport(CoreLocation)
import CoreLocation
import UIKit
#endif

/// Adapts the app's Core Location subscription to M14. No coordinate or
/// location value is retained or passed through this boundary.
@MainActor
public final class LocationKeepaliveAdapter: NSObject {
    #if os(iOS) && canImport(CoreLocation)
    private var manager: CLLocationManager?
    private var permissionRequest: CLLocationManager?
    private var interrupted: (@MainActor @Sendable (FailureCode) -> Void)?
    private var startedAt: Date?
    private var authorization: CLAuthorizationStatus?
    private var startedInForeground = false
    private var receivedCurrentUpdate = false
    #endif

    public override init() {
        super.init()
    }

    public var observation: KeepaliveServiceDisposition {
        #if os(iOS) && canImport(CoreLocation)
        guard let manager else { return .stoppedObserved }
        let current = manager.authorizationStatus
        guard Self.canReceiveUpdates(current, startedInForeground: startedInForeground) else { return .denied }
        guard current == authorization, receivedCurrentUpdate else { return .unknown(Self.awaitingUpdate) }
        return .runningObserved
        #else
        return .stoppedObserved
        #endif
    }

    /// Called only from the scoped, explicit foreground permission action.
    public func requestAuthorization() throws {
        #if os(iOS) && canImport(CoreLocation)
        guard Self.backgroundModeDeclared, Self.hasDescription("NSLocationWhenInUseUsageDescription"),
              Self.hasDescription("NSLocationAlwaysAndWhenInUseUsageDescription"),
              UIApplication.shared.applicationState == .active else { throw Self.unavailable }
        guard permissionRequest == nil else { return }
        let request = CLLocationManager()
        switch request.authorizationStatus {
        case .notDetermined:
            permissionRequest = request
            request.delegate = self
            request.requestAlwaysAuthorization()
        case .denied, .restricted:
            throw Self.denied
        default:
            break
        }
        #else
        throw Self.unavailable
        #endif
    }

    public func start(interrupted: @escaping @MainActor @Sendable (FailureCode) -> Void) throws {
        #if os(iOS) && canImport(CoreLocation)
        guard Self.backgroundModeDeclared, Self.hasDescription("NSLocationWhenInUseUsageDescription"),
              manager == nil else { throw Self.unavailable }
        let location = CLLocationManager()
        let current = location.authorizationStatus
        let foreground = UIApplication.shared.applicationState == .active
        guard Self.canReceiveUpdates(current, startedInForeground: foreground) else {
            if current == .denied || current == .restricted { throw Self.denied }
            throw Self.unavailable
        }
        location.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        location.distanceFilter = 4
        location.allowsBackgroundLocationUpdates = true
        location.pausesLocationUpdatesAutomatically = false
        location.showsBackgroundLocationIndicator = true
        manager = location
        self.interrupted = interrupted
        startedAt = Date()
        authorization = current
        startedInForeground = foreground
        receivedCurrentUpdate = false
        location.delegate = self
        location.startUpdatingLocation()
        #else
        throw Self.unavailable
        #endif
    }

    public func stop() {
        #if os(iOS) && canImport(CoreLocation)
        let current = manager
        manager = nil
        interrupted = nil
        startedAt = nil
        authorization = nil
        startedInForeground = false
        receivedCurrentUpdate = false
        current?.delegate = nil
        current?.stopUpdatingLocation()
        current?.allowsBackgroundLocationUpdates = false
        permissionRequest?.delegate = nil
        permissionRequest = nil
        #endif
    }

    #if os(iOS) && canImport(CoreLocation)
    static func canReceiveUpdates(_ status: CLAuthorizationStatus, startedInForeground: Bool) -> Bool {
        status == .authorizedAlways || (status == .authorizedWhenInUse && startedInForeground)
    }

    private static var backgroundModeDeclared: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
    }

    private static func hasDescription(_ key: String) -> Bool {
        guard let description = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return false }
        return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    #endif

    private static let unavailable = Failure(classification: .init(domain: .authorization, code: .unavailable,
        phase: .acquiring, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability))
    private static let denied = Failure(classification: .init(domain: .authorization, code: .userRejected,
        phase: .acquiring, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability))
    private static let awaitingUpdate = Failure(classification: .init(domain: .system, code: .unknownOutcome,
        phase: .observing, retry: .safeRead, effectCertainty: .unknown, recoveryAction: .retrySafeRead))
}

#if os(iOS) && canImport(CoreLocation)
// Core Location invokes the delegate on the run loop that created its manager.
extension LocationKeepaliveAdapter: @preconcurrency CLLocationManagerDelegate {
    public func locationManagerDidChangeAuthorization(_ location: CLLocationManager) {
        let current = location.authorizationStatus
        if location === permissionRequest, current != .notDetermined {
            location.delegate = nil
            permissionRequest = nil
        }
        guard location === manager else { return }
        guard Self.canReceiveUpdates(current, startedInForeground: startedInForeground) else {
            interrupted?(.userRejected)
            return
        }
        if current != authorization {
            authorization = current
            receivedCurrentUpdate = false
            startedAt = Date()
        }
    }

    public func locationManager(_ location: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard location === manager, let startedAt, location.authorizationStatus == authorization else { return }
        let now = Date()
        // A cached value predating this subscription cannot confirm it. Read
        // only the time on the callback, then discard the entire location value.
        if locations.contains(where: { $0.timestamp >= startedAt && $0.timestamp <= now }) {
            receivedCurrentUpdate = true
        }
    }

    public func locationManager(_ location: CLLocationManager, didFailWithError error: any Error) {
        guard location === manager else { return }
        receivedCurrentUpdate = false
        switch (error as? CLError)?.code {
        case .locationUnknown: break
        case .denied: interrupted?(.userRejected)
        default: interrupted?(.unavailable)
        }
    }

    public func locationManagerDidPauseLocationUpdates(_ location: CLLocationManager) {
        if location === manager { interrupted?(.unavailable) }
    }
}
#endif
