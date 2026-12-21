import Foundation
#if canImport(CoreLocation)
import CoreLocation
#endif

/// Opt-in location tagging seam so unit tests can assert zero CoreLocation usage when disabled.
@MainActor
public protocol LocationTaggingProvider: AnyObject {
    var latestSample: LocationSample? { get }
    var isActive: Bool { get }
    var onSample: (@MainActor (LocationSample) -> Void)? { get set }

    func setEnabled(_ enabled: Bool)
}

/// No-op provider used in tests or non-location configurations.
@MainActor
public final class NullLocationTaggingProvider: LocationTaggingProvider {
    public var latestSample: LocationSample? = nil
    public private(set) var isActive = false
    public var onSample: (@MainActor (LocationSample) -> Void)?

    public init() {}
    public func setEnabled(_ enabled: Bool) {
        isActive = enabled
    }
}

#if canImport(CoreLocation)
/// Real `CoreLocation` provider that NEVER instantiates or prompts `CLLocationManager`
/// unless `setEnabled(true)` is explicitly called after user opt-in.
@MainActor
public final class CoreLocationTaggingProvider: NSObject, LocationTaggingProvider {
    public nonisolated static let maxFixAgeSeconds: TimeInterval = 60

    public private(set) var latestSample: LocationSample?
    public private(set) var isActive = false
    public private(set) var enabledAt: Date?
    public var onSample: (@MainActor (LocationSample) -> Void)?

    private var manager: CLLocationManager?

    public override init() {
        super.init()
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isActive else { return }
        isActive = enabled
        if enabled {
            enabledAt = Date()
            latestSample = nil
            let mgr = manager ?? {
                let created = CLLocationManager()
                created.desiredAccuracy = kCLLocationAccuracyBest
                created.distanceFilter = 5
                created.delegate = self
                manager = created
                return created
            }()
            #if os(iOS)
            if mgr.authorizationStatus == .notDetermined {
                mgr.requestWhenInUseAuthorization()
            }
            #endif
            mgr.startUpdatingLocation()
        } else {
            manager?.stopUpdatingLocation()
            enabledAt = nil
            latestSample = nil
        }
    }
}

extension CoreLocationTaggingProvider: CLLocationManagerDelegate {
    public nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        guard let last = locations.last, last.horizontalAccuracy >= 0 else { return }
        // Reject stale cached fixes older than maxFixAgeSeconds.
        let age = abs(Date().timeIntervalSince(last.timestamp))
        guard age <= CoreLocationTaggingProvider.maxFixAgeSeconds else { return }
        let sample = LocationSample(
            timestampUTC: last.timestamp,
            latitude: last.coordinate.latitude,
            longitude: last.coordinate.longitude,
            altitudeMeters: last.verticalAccuracy >= 0 ? last.altitude : nil,
            horizontalAccuracyMeters: last.horizontalAccuracy,
            speedMetersPerSecond: last.speed >= 0 ? last.speed : nil,
            courseDegrees: last.course >= 0 ? last.course : nil
        )
        guard let sample else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }
            // Never accept a cached location captured before the user opted into location tagging.
            if let consentAt = self.enabledAt, sample.timestampUTC < consentAt.addingTimeInterval(-1) {
                return
            }
            self.latestSample = sample
            self.onSample?(sample)
        }
    }
}
#endif
