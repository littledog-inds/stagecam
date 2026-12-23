import Foundation
#if canImport(CoreLocation)
import CoreLocation
#endif

/// Observable lifecycle and permission state for opt-in GPS take tagging.
public enum LocationTaggingStatus: Equatable, Sendable {
    case disabled
    case idleWaitingForTake
    case requestingAuthorization
    case active
    case denied(String)
    case unavailable(String)

    public var warningMessage: String? {
        switch self {
        case .denied(let reason), .unavailable(let reason):
            return reason
        case .disabled, .idleWaitingForTake, .requestingAuthorization, .active:
            return nil
        }
    }
}

/// Platform-neutral validation rules for GPS fixes before they are accepted into take metadata.
public enum LocationFixValidator {
    /// Reject cached fixes older than 60 seconds (or skewed > 60 s into the future).
    public static let maxFixAgeSeconds: TimeInterval = 60
    /// Reject coarse/inaccurate fixes worse than 100 m horizontal accuracy.
    public static let maxHorizontalAccuracyMeters: Double = 100

    public static func accepts(
        timestamp: Date,
        horizontalAccuracyMeters: Double?,
        now: Date,
        enabledAt: Date?,
        maxAgeSeconds: TimeInterval = maxFixAgeSeconds,
        maxHorizontalAccuracyMeters: Double = maxHorizontalAccuracyMeters
    ) -> Bool {
        if let accuracy = horizontalAccuracyMeters {
            guard accuracy.isFinite, accuracy >= 0, accuracy <= maxHorizontalAccuracyMeters else {
                return false
            }
        }
        let age = abs(now.timeIntervalSince(timestamp))
        guard age <= maxAgeSeconds else { return false }
        if let consentAt = enabledAt, timestamp < consentAt.addingTimeInterval(-1) {
            return false
        }
        return true
    }
}

/// Opt-in location tagging seam so unit tests can assert zero CoreLocation usage when disabled.
@MainActor
public protocol LocationTaggingProvider: AnyObject {
    var latestSample: LocationSample? { get }
    var isActive: Bool { get }
    var status: LocationTaggingStatus { get }
    var onSample: (@MainActor (LocationSample) -> Void)? { get set }
    var onStatusChanged: (@MainActor (LocationTaggingStatus) -> Void)? { get set }

    func setEnabled(_ enabled: Bool)
    func setTakeActive(_ active: Bool)
    func setAppInBackground(_ inBackground: Bool)
}

public extension LocationTaggingProvider {
    var status: LocationTaggingStatus {
        isActive ? .active : .disabled
    }

    var onStatusChanged: (@MainActor (LocationTaggingStatus) -> Void)? {
        get { nil }
        set {}
    }

    func setTakeActive(_ active: Bool) {}
    func setAppInBackground(_ inBackground: Bool) {}
}

/// No-op provider used in tests or non-location configurations.
@MainActor
public final class NullLocationTaggingProvider: LocationTaggingProvider {
    public var latestSample: LocationSample? = nil
    public private(set) var isActive = false
    public private(set) var status: LocationTaggingStatus = .disabled
    public var onSample: (@MainActor (LocationSample) -> Void)?
    public var onStatusChanged: (@MainActor (LocationTaggingStatus) -> Void)?

    public init() {}

    public func setEnabled(_ enabled: Bool) {
        isActive = enabled
        status = enabled ? .active : .disabled
        onStatusChanged?(status)
    }
}

/// Authorization state mapped cleanly from `CLAuthorizationStatus` for cross-platform testing.
public enum LocationAuthorizationState: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted
}

/// Testable driver abstraction over `CLLocationManager` so take-scoped start/stop, background
/// pausing, and permission-denial recovery can be unit-tested on macOS and iPad Simulator.
@MainActor
public protocol LocationManagerDriver: AnyObject {
    var authorizationState: LocationAuthorizationState { get }
    func requestWhenInUseAuthorization()
    func startUpdatingLocation()
    func stopUpdatingLocation()
}

#if canImport(CoreLocation)
@MainActor
private final class SystemCLLocationManagerDriver: LocationManagerDriver {
    let manager: CLLocationManager

    init(delegate: CLLocationManagerDelegate) {
        let created = CLLocationManager()
        created.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        created.distanceFilter = 10
        #if os(iOS)
        created.pausesLocationUpdatesAutomatically = true
        #endif
        created.delegate = delegate
        self.manager = created
    }

    var authorizationState: LocationAuthorizationState {
        switch manager.authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .authorizedAlways:
            return .authorized
        #if os(iOS)
        case .authorizedWhenInUse:
            return .authorized
        #endif
        @unknown default:
            return .denied
        }
    }

    func requestWhenInUseAuthorization() {
        #if os(iOS)
        manager.requestWhenInUseAuthorization()
        #endif
    }

    func startUpdatingLocation() {
        manager.startUpdatingLocation()
    }

    func stopUpdatingLocation() {
        manager.stopUpdatingLocation()
    }
}

/// Real `CoreLocation` provider that NEVER instantiates or prompts `CLLocationManager`
/// unless `setEnabled(true)` is explicitly called after user opt-in, restricts active GPS
/// hardware updates strictly to active takes, pauses when no take is active or the app
/// backgrounds while idle, enforces accuracy/staleness bounds, and surfaces permission denials.
@MainActor
public final class CoreLocationTaggingProvider: NSObject, LocationTaggingProvider {
    public nonisolated static let maxFixAgeSeconds: TimeInterval = LocationFixValidator.maxFixAgeSeconds
    public nonisolated static let maxHorizontalAccuracyMeters: Double = LocationFixValidator.maxHorizontalAccuracyMeters

    public private(set) var latestSample: LocationSample?
    /// `true` strictly while the underlying location manager is actively running updates.
    public private(set) var isActive = false
    public private(set) var isOptedIn = false
    public private(set) var isTakeActive = false
    public private(set) var isAppBackgrounded = false
    public private(set) var enabledAt: Date?
    public private(set) var status: LocationTaggingStatus = .disabled
    public var onSample: (@MainActor (LocationSample) -> Void)?
    public var onStatusChanged: (@MainActor (LocationTaggingStatus) -> Void)?

    private var driver: (any LocationManagerDriver)?
    private let driverFactory: (@MainActor (CLLocationManagerDelegate) -> any LocationManagerDriver)?
    private let dateNow: @Sendable () -> Date

    public override init() {
        self.driverFactory = nil
        self.dateNow = Date.init
        super.init()
    }

    internal init(
        driverFactory: @escaping @MainActor (CLLocationManagerDelegate) -> any LocationManagerDriver,
        dateNow: @escaping @Sendable () -> Date = Date.init
    ) {
        self.driverFactory = driverFactory
        self.dateNow = dateNow
        super.init()
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isOptedIn else { return }
        isOptedIn = enabled
        if enabled {
            enabledAt = dateNow()
            latestSample = nil
            let activeDriver = ensureDriver()
            if activeDriver.authorizationState == .notDetermined {
                activeDriver.requestWhenInUseAuthorization()
            }
            reconcileUpdates()
        } else {
            stopLocationHardware()
            enabledAt = nil
            latestSample = nil
            updateStatus(.disabled)
        }
    }

    public func setTakeActive(_ active: Bool) {
        guard active != isTakeActive else { return }
        isTakeActive = active
        if !active {
            // Clear stale take-bound fix when no take needs GPS.
            latestSample = nil
        }
        reconcileUpdates()
    }

    public func setAppInBackground(_ inBackground: Bool) {
        guard inBackground != isAppBackgrounded else { return }
        isAppBackgrounded = inBackground
        reconcileUpdates()
    }

    /// Processes an incoming fix (used by both `CLLocationManagerDelegate` and deterministic unit tests).
    @discardableResult
    public func ingestLocationFix(
        timestampUTC: Date,
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double? = nil,
        horizontalAccuracyMeters: Double,
        speedMetersPerSecond: Double? = nil,
        courseDegrees: Double? = nil
    ) -> Bool {
        guard isOptedIn, isTakeActive, isActive else { return false }
        let now = dateNow()
        guard LocationFixValidator.accepts(
            timestamp: timestampUTC,
            horizontalAccuracyMeters: horizontalAccuracyMeters,
            now: now,
            enabledAt: enabledAt
        ) else {
            return false
        }
        guard let sample = LocationSample(
            timestampUTC: timestampUTC,
            latitude: latitude,
            longitude: longitude,
            altitudeMeters: altitudeMeters,
            horizontalAccuracyMeters: horizontalAccuracyMeters,
            speedMetersPerSecond: speedMetersPerSecond,
            courseDegrees: courseDegrees
        ) else {
            return false
        }
        latestSample = sample
        onSample?(sample)
        return true
    }

    /// Handles authorization changes cleanly from either `CLLocationManagerDelegate` or tests.
    public func handleAuthorizationChange(_ state: LocationAuthorizationState) {
        guard isOptedIn else {
            stopLocationHardware()
            updateStatus(.disabled)
            return
        }
        switch state {
        case .denied:
            stopLocationHardware()
            latestSample = nil
            updateStatus(.denied("Location access is denied. Enable When-In-Use Location in Settings to tag takes with GPS."))
        case .restricted:
            stopLocationHardware()
            latestSample = nil
            updateStatus(.denied("Location access is restricted on this device. GPS take tagging is unavailable."))
        case .notDetermined:
            stopLocationHardware()
            updateStatus(.requestingAuthorization)
        case .authorized:
            reconcileUpdates()
        }
    }

    /// Handles CoreLocation errors without leaking coordinates.
    public func handleLocationError(code: CLError.Code, description: String) {
        guard isOptedIn else { return }
        switch code {
        case .denied:
            stopLocationHardware()
            latestSample = nil
            updateStatus(.denied("Location access was denied. Enable When-In-Use Location in Settings to tag takes with GPS."))
        case .locationUnknown:
            // Transient fix acquisition delay; keep updates active while take is rolling.
            break
        default:
            updateStatus(.unavailable("GPS fix unavailable: \(description)"))
        }
    }

    private func ensureDriver() -> any LocationManagerDriver {
        if let existing = driver {
            return existing
        }
        let created = driverFactory?(self) ?? SystemCLLocationManagerDriver(delegate: self)
        driver = created
        return created
    }

    private func reconcileUpdates() {
        guard isOptedIn else {
            stopLocationHardware()
            updateStatus(.disabled)
            return
        }
        let activeDriver = ensureDriver()
        let auth = activeDriver.authorizationState
        switch auth {
        case .denied:
            stopLocationHardware()
            latestSample = nil
            updateStatus(.denied("Location access is denied. Enable When-In-Use Location in Settings to tag takes with GPS."))
            return
        case .restricted:
            stopLocationHardware()
            latestSample = nil
            updateStatus(.denied("Location access is restricted on this device. GPS take tagging is unavailable."))
            return
        case .notDetermined:
            stopLocationHardware()
            updateStatus(.requestingAuthorization)
            return
        case .authorized:
            break
        }

        // Only run GPS hardware when a take is active. When idle or backgrounded without an
        // active take, keep `CLLocationManager` completely stopped to save battery.
        let shouldRun = isTakeActive && !isAppBackgrounded
        if shouldRun {
            if !isActive {
                activeDriver.startUpdatingLocation()
                isActive = true
            }
            updateStatus(.active)
        } else {
            stopLocationHardware()
            updateStatus(.idleWaitingForTake)
        }
    }

    private func stopLocationHardware() {
        if isActive {
            driver?.stopUpdatingLocation()
            isActive = false
        } else {
            driver?.stopUpdatingLocation()
        }
    }

    private func updateStatus(_ next: LocationTaggingStatus) {
        guard next != status else { return }
        status = next
        onStatusChanged?(next)
    }
}

extension CoreLocationTaggingProvider: CLLocationManagerDelegate {
    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let mapped: LocationAuthorizationState
        switch manager.authorizationStatus {
        case .notDetermined:
            mapped = .notDetermined
        case .denied:
            mapped = .denied
        case .restricted:
            mapped = .restricted
        case .authorizedAlways:
            mapped = .authorized
        #if os(iOS)
        case .authorizedWhenInUse:
            mapped = .authorized
        #endif
        @unknown default:
            mapped = .denied
        }
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChange(mapped)
        }
    }

    public nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: any Error
    ) {
        let clCode = (error as? CLError)?.code ?? .locationUnknown
        let description = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.handleLocationError(code: clCode, description: description)
        }
    }

    public nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        guard let last = locations.last, last.horizontalAccuracy >= 0 else { return }
        // Fast off-main pre-filter for obvious staleness or coarse accuracy before hopping to MainActor.
        guard LocationFixValidator.accepts(
            timestamp: last.timestamp,
            horizontalAccuracyMeters: last.horizontalAccuracy,
            now: Date(),
            enabledAt: nil
        ) else {
            return
        }
        let timestamp = last.timestamp
        let lat = last.coordinate.latitude
        let lon = last.coordinate.longitude
        let alt = last.verticalAccuracy >= 0 ? last.altitude : nil
        let hAcc = last.horizontalAccuracy
        let speed = last.speed >= 0 ? last.speed : nil
        let course = last.course >= 0 ? last.course : nil
        Task { @MainActor [weak self] in
            _ = self?.ingestLocationFix(
                timestampUTC: timestamp,
                latitude: lat,
                longitude: lon,
                altitudeMeters: alt,
                horizontalAccuracyMeters: hAcc,
                speedMetersPerSecond: speed,
                courseDegrees: course
            )
        }
    }
}
#endif
