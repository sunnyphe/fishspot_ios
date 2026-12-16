import CoreLocation
import Foundation

/// 地图视野记忆：记住用户上一次离开地图时的中心与缩放。
///
/// 地图页是用 `if app.tab == .album … else …` 切换的，每次回到地图都会重建 MKMapView，
/// 所以视野必须存在视图之外。这里刻意不用 `@Published`：用户拖动地图时每帧都回写，
/// 走 AppState 会让整个界面跟着重绘。
///
/// 坐标统一按 **WGS-84** 存储（与业务数据一致）：标准/卫星底图是 GCJ-02，
/// 历史影像是 WGS-84，地图层负责按当前模式换算，切模式时视野不会漂移。
enum MapCameraStore {
    private static let latKey = "fs_mapLastLatWgs"
    private static let lonKey = "fs_mapLastLonWgs"
    private static let spanKey = "fs_mapLastSpan"
    private static let savedKey = "fs_mapHasCameraWgs"

    // 旧版本存的是 GCJ-02 底图坐标，第一次读取时折算回 WGS-84
    private static let legacyLatKey = "fs_mapLastLat"
    private static let legacyLonKey = "fs_mapLastLon"
    private static let legacySavedKey = "fs_mapHasCamera"

    /// 还没有任何记录时给详情页跳转用的默认视野：2.5km 能看清塘口/岸线
    static let defaultFocusSpan: CLLocationDistance = 2500

    /// 上一次地图视野的中心（WGS-84）；从没打开过地图时为 nil
    static var lastCenter: CLLocationCoordinate2D? {
        let d = UserDefaults.standard
        if d.bool(forKey: savedKey) {
            let lat = d.double(forKey: latKey)
            let lon = d.double(forKey: lonKey)
            guard lat != 0, lon != 0 else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        if d.bool(forKey: legacySavedKey) {
            let lat = d.double(forKey: legacyLatKey)
            let lon = d.double(forKey: legacyLonKey)
            guard lat != 0, lon != 0 else { return nil }
            let w = ChinaCoord.fromMap(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            return w
        }
        return nil
    }

    /// 上一次离开地图时的缩放（米）。没有记录时返回 nil，由调用方决定默认值
    static var lastSpan: CLLocationDistance? {
        let d = UserDefaults.standard
        guard d.bool(forKey: savedKey) || d.bool(forKey: legacySavedKey) else { return nil }
        let span = d.double(forKey: spanKey)
        return span > 50 ? span : nil
    }

    /// 从详情页点「地图」时用：有历史就完全沿用，没历史才用默认的近景
    static var focusSpan: CLLocationDistance {
        lastSpan ?? defaultFocusSpan
    }

    /// 保存地图中心（WGS-84）与米制跨度
    static func save(center: CLLocationCoordinate2D, span: CLLocationDistance) {
        guard span > 50, CLLocationCoordinate2DIsValid(center) else { return }
        let d = UserDefaults.standard
        d.set(center.latitude, forKey: latKey)
        d.set(center.longitude, forKey: lonKey)
        d.set(span, forKey: spanKey)
        d.set(true, forKey: savedKey)
    }
}
