import CoreLocation
import Foundation

/// 地图视野记忆：记住用户上一次离开地图时的中心与缩放。
///
/// 地图页是用 `if app.tab == .album … else …` 切换的，每次回到地图都会重建 MKMapView，
/// 所以视野必须存在视图之外。这里刻意不用 `@Published`：用户拖动地图时每帧都回写，
/// 走 AppState 会让整个界面跟着重绘。
enum MapCameraStore {
    private static let latKey = "fs_mapLastLat"
    private static let lonKey = "fs_mapLastLon"
    private static let spanKey = "fs_mapLastSpan"
    private static let savedKey = "fs_mapHasCamera"

    /// 还没有任何记录时给详情页跳转用的默认视野：2.5km 能看清塘口/岸线
    static let defaultFocusSpan: CLLocationDistance = 2500

    /// 上一次地图视野的中心；从没打开过地图时为 nil
    static var lastCenter: CLLocationCoordinate2D? {
        let d = UserDefaults.standard
        guard d.bool(forKey: savedKey) else { return nil }
        let lat = d.double(forKey: latKey)
        let lon = d.double(forKey: lonKey)
        guard lat != 0, lon != 0 else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// 上一次离开地图时的缩放（米）。没有记录时返回 nil，由调用方决定默认值
    static var lastSpan: CLLocationDistance? {
        let d = UserDefaults.standard
        guard d.bool(forKey: savedKey) else { return nil }
        let span = d.double(forKey: spanKey)
        return span > 50 ? span : nil
    }

    /// 从详情页点「地图」时用：有历史就完全沿用，没历史才用默认的近景
    static var focusSpan: CLLocationDistance {
        lastSpan ?? defaultFocusSpan
    }

    static func save(center: CLLocationCoordinate2D, span: CLLocationDistance) {
        guard span > 50, CLLocationCoordinate2DIsValid(center) else { return }
        let d = UserDefaults.standard
        d.set(center.latitude, forKey: latKey)
        d.set(center.longitude, forKey: lonKey)
        d.set(span, forKey: spanKey)
        d.set(true, forKey: savedKey)
    }
}
