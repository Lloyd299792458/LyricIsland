import CoreLocation
import Foundation
import UIKit

/// 实时定位快照（仅在 App 内展示，不推送至灵动岛或桌面组件）
struct LiveLocationSnapshot: Codable, Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var altitude: Double
    var horizontalAccuracy: Double
    var speedMps: Double
    var course: Double
    var cityDistrict: String
    var fullAddress: String
    var timestamp: Date

    var coordinateText: String {
        let latDir = latitude >= 0 ? "N" : "S"
        let lonDir = longitude >= 0 ? "E" : "W"
        return String(format: "%.5f°%@, %.5f°%@", abs(latitude), latDir, abs(longitude), lonDir)
    }

    var speedKmhText: String {
        let validSpeed = max(0, speedMps) * 3.6
        return String(format: "%.1f km/h", validSpeed)
    }

    var altitudeText: String {
        String(format: "%.1f m", altitude)
    }

    var accuracyText: String {
        horizontalAccuracy >= 0 ? String(format: "±%.0f m", horizontalAccuracy) : "未知"
    }

    var displayTitle: String {
        if !cityDistrict.isEmpty {
            return cityDistrict
        }
        return coordinateText
    }
}

/// 前台 + 后台持续实时定位服务（仅用于 App 内实时显示当前位置，不显示在灵动岛上）
@MainActor
final class BackgroundLocationService: NSObject, ObservableObject {
    enum TrackingStatus: Equatable {
        case stopped
        case waitingPermission
        case locating
        case tracking(isBackgroundAlways: Bool)
        case denied
        case failed(String)

        var label: String {
            switch self {
            case .stopped:
                return "未开启"
            case .waitingPermission:
                return "等待授权"
            case .locating:
                return "定位中..."
            case .tracking(let isAlways):
                return isAlways ? "后台持续定位中" : "定位中（仅前台/活跃）"
            case .denied:
                return "无定位权限"
            case .failed(let msg):
                return msg
            }
        }
    }

    @Published private(set) var isTrackingEnabled: Bool
    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    @Published private(set) var status: TrackingStatus = .stopped
    @Published private(set) var snapshot: LiveLocationSnapshot?
    @Published private(set) var updateCount: Int = 0

    private let locationManager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var lastGeocodedLocation: CLLocation?
    private var lastGeocodeTime: Date = .distantPast
    private var hasRequestedAlwaysUpgrade = false

    private static let enabledKey = "lyric_island_bg_location_enabled_v1"
    private static let cacheKey = "lyric_island_bg_location_snapshot_v1"
    private static let minGeocodeInterval: TimeInterval = 10
    private static let minGeocodeDistance: CLLocationDistance = 30

    private var hasBackgroundLocationMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    override init() {
        let savedEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        self.isTrackingEnabled = savedEnabled
        self.authorizationStatus = locationManager.authorizationStatus
        super.init()

        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = 5
        locationManager.activityType = .other
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = true

        if hasBackgroundLocationMode {
            locationManager.allowsBackgroundLocationUpdates = true
        }

        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(LiveLocationSnapshot.self, from: data) {
            self.snapshot = cached
        }

        syncStatusAndResumeIfNeeded()
    }

    var isAlwaysAuthorized: Bool {
        authorizationStatus == .authorizedAlways
    }

    var isAnyAuthorized: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    var needsAlwaysUpgrade: Bool {
        isTrackingEnabled && authorizationStatus == .authorizedWhenInUse
    }

    func toggleTracking() {
        if isTrackingEnabled {
            stopTracking()
        } else {
            startTracking()
        }
    }

    func startTracking() {
        isTrackingEnabled = true
        UserDefaults.standard.set(true, forKey: Self.enabledKey)

        authorizationStatus = locationManager.authorizationStatus
        switch authorizationStatus {
        case .notDetermined:
            status = .waitingPermission
            locationManager.requestAlwaysAuthorization()
        case .authorizedWhenInUse:
            beginUpdatingLocation()
            if !hasRequestedAlwaysUpgrade {
                hasRequestedAlwaysUpgrade = true
                locationManager.requestAlwaysAuthorization()
            }
        case .authorizedAlways:
            beginUpdatingLocation()
        case .denied, .restricted:
            status = .denied
        @unknown default:
            status = .waitingPermission
        }
    }

    func stopTracking() {
        isTrackingEnabled = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        locationManager.stopUpdatingLocation()
        geocoder.cancelGeocode()
        status = .stopped
    }

    func requestAlwaysAuthorizationUpgrade() {
        guard locationManager.authorizationStatus == .authorizedWhenInUse else {
            openAppSettings()
            return
        }
        hasRequestedAlwaysUpgrade = true
        locationManager.requestAlwaysAuthorization()
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func refreshAddressNow() {
        guard let snap = snapshot else { return }
        let loc = CLLocation(latitude: snap.latitude, longitude: snap.longitude)
        lastGeocodeTime = .distantPast
        reverseGeocodeIfNeeded(for: loc, force: true)
    }

    private func syncStatusAndResumeIfNeeded() {
        authorizationStatus = locationManager.authorizationStatus
        guard isTrackingEnabled else {
            status = .stopped
            return
        }

        switch authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            beginUpdatingLocation()
        case .denied, .restricted:
            status = .denied
        case .notDetermined:
            status = .waitingPermission
        @unknown default:
            status = .stopped
        }
    }

    private func beginUpdatingLocation() {
        if hasBackgroundLocationMode {
            locationManager.allowsBackgroundLocationUpdates = true
        }
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = true
        locationManager.startUpdatingLocation()
        status = snapshot == nil ? .locating : .tracking(isBackgroundAlways: isAlwaysAuthorized)
    }

    private func handleLocationUpdate(_ location: CLLocation) {
        guard location.horizontalAccuracy >= 0 else { return }

        updateCount += 1
        let existingCity = snapshot?.cityDistrict ?? ""
        let existingAddress = snapshot?.fullAddress ?? ""

        let updated = LiveLocationSnapshot(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.altitude,
            horizontalAccuracy: location.horizontalAccuracy,
            speedMps: location.speed,
            course: location.course,
            cityDistrict: existingCity,
            fullAddress: existingAddress,
            timestamp: location.timestamp
        )

        snapshot = updated
        status = .tracking(isBackgroundAlways: isAlwaysAuthorized)
        persist(updated)

        reverseGeocodeIfNeeded(for: location, force: false)
    }

    private func reverseGeocodeIfNeeded(for location: CLLocation, force: Bool) {
        let now = Date()
        if !force {
            let elapsed = now.timeIntervalSince(lastGeocodeTime)
            let moved = lastGeocodedLocation?.distance(from: location) ?? .greatestFiniteMagnitude
            let missingAddress = (snapshot?.fullAddress.isEmpty ?? true)
            if !missingAddress && elapsed < Self.minGeocodeInterval && moved < Self.minGeocodeDistance {
                return
            }
            if elapsed < 3.0 {
                return
            }
        }

        lastGeocodeTime = now
        lastGeocodedLocation = location

        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "zh_CN")) { [weak self] placemarks, _ in
            guard let self, let pm = placemarks?.first else { return }
            let city = (pm.locality ?? pm.administrativeArea ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let district = (pm.subLocality ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let street = [pm.thoroughfare, pm.subThoroughfare]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")

            let cityDistrict: String
            if !city.isEmpty && !district.isEmpty && city != district {
                cityDistrict = "\(city) · \(district)"
            } else if !city.isEmpty {
                cityDistrict = city
            } else if !district.isEmpty {
                cityDistrict = district
            } else {
                cityDistrict = pm.name ?? ""
            }

            let fullParts = [pm.administrativeArea, pm.locality, pm.subLocality, street, pm.name]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var deduped: [String] = []
            for part in fullParts {
                if !deduped.contains(where: { $0 == part || $0.contains(part) }) {
                    deduped.append(part)
                }
            }
            let fullAddress = deduped.joined(separator: " ")

            Task { @MainActor [weak self] in
                guard let self, var current = self.snapshot else { return }
                current.cityDistrict = cityDistrict
                current.fullAddress = fullAddress
                self.snapshot = current
                self.persist(current)
            }
        }
    }

    private func persist(_ snapshot: LiveLocationSnapshot) {
        if let encoded = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(encoded, forKey: Self.cacheKey)
        }
    }
}

extension BackgroundLocationService: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let auth = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = auth
            guard self.isTrackingEnabled else {
                self.status = .stopped
                return
            }
            switch auth {
            case .authorizedAlways, .authorizedWhenInUse:
                self.beginUpdatingLocation()
            case .denied, .restricted:
                self.locationManager.stopUpdatingLocation()
                self.status = .denied
            case .notDetermined:
                self.status = .waitingPermission
            @unknown default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor [weak self] in
            self?.handleLocationUpdate(latest)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let nsError = error as NSError
        // kCLErrorLocationUnknown 表示暂时无法获取位置，系统会继续重试，不打断状态
        if nsError.domain == kCLErrorDomain && nsError.code == CLError.locationUnknown.rawValue {
            return
        }
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.snapshot == nil {
                self.status = .failed("定位失败: \(message)")
            }
        }
    }
}
