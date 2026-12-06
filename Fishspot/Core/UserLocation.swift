import Combine
import CoreLocation
import Foundation

/// 地图页「定位到我」用。
///
/// 只有用户点按钮时才请求权限与定位：不在 App 启动时弹权限框，
/// 也不后台持续定位（省电，App Store 审核也省事）。
final class UserLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = UserLocation()

    /// 最近一次定位结果
    @Published private(set) var coordinate: CLLocationCoordinate2D?
    @Published private(set) var locating = false
    /// 权限被拒 / 定位服务关闭
    @Published private(set) var denied = false
    /// 每次拿到新定位 +1。`CLLocationCoordinate2D` 不是 Equatable，
    /// 用这个计数当 `onChange` 的 key 才不会漏掉「同一位置再点一次」
    @Published private(set) var fixToken = 0

    private let manager = CLLocationManager()
    private var wanted = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }
    func request() {
        wanted = true
        guard CLLocationManager.locationServicesEnabled() else {
            denied = true
            locating = false
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            locating = true
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            denied = true
            locating = false
        default:
            locating = true
            manager.requestLocation()
        }
    }

    // MARK: - CLLocationManagerDelegate
    // 回调是系统在主线程投递的，这里再兜一次主线程，避免偶发的后台队列回调

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                self.denied = false
                if self.wanted {
                    self.locating = true
                    self.manager.requestLocation()
                }
            case .denied, .restricted:
                self.denied = true
                self.locating = false
            default:
                break
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.coordinate = loc.coordinate
            self.locating = false
            self.denied = false
            self.fixToken += 1
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.locating = false
            if (error as NSError).code == CLError.denied.rawValue {
                self.denied = true
            }
        }
    }
}
