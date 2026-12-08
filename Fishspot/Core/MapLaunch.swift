import Foundation
import UIKit

/// 导航去哪个 App。网页端是弹出「高德 / 百度 / 苹果」三选，
/// iOS 上只留常用的两个：高德（国内钓鱼人标配）与系统地图。
enum MapApp: String, CaseIterable, Identifiable {
    case amap
    case apple

    var id: String { rawValue }

    var title: String {
        switch self {
        case .amap: return "高德地图"
        case .apple: return "苹果地图"
        }
    }

    var icon: String {
        switch self {
        case .amap: return "location.north.circle"
        case .apple: return "map"
        }
    }
}

enum MapLauncher {
    /// 唤起导航。
    /// 高德的 `iosamap://` 需要在 Info.plist 里登记 LSApplicationQueriesSchemes 才能用
    /// `canOpenURL` 探测；这里不做探测，直接 open，失败再退到高德 H5 导航页，
    /// 少一处配置也不会出现「点了没反应」。
    static func navigate(_ app: MapApp, lat: Double, lng: Double, name: String) {
        let label = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        // 库里存 WGS-84；高德与苹果地图在国内都按 GCJ-02 解析，不转会导到 500 米外
        let (gLat, gLng) = ChinaCoord.wgs2gcj(lat, lng)

        switch app {
        case .amap:
            let scheme = "iosamap://path?sourceApplication=fishspot&dlat=\(gLat)&dlon=\(gLng)&dname=\(label)&dev=0&t=0"
            if let u = URL(string: scheme), UIApplication.shared.canOpenURL(u) {
                UIApplication.shared.open(u)
                return
            }
            // 注意高德 H5 的坐标顺序是「经度,纬度」
            let web = "https://uri.amap.com/navigation?to=\(gLng),\(gLat),\(label)&mode=car&policy=1&coordinate=gaode&callnative=1&src=fishspot"
            if let u = URL(string: web) {
                UIApplication.shared.open(u)
            }

        case .apple:
            let s = "http://maps.apple.com/?daddr=\(gLat),\(gLng)&dirflg=d&q=\(label)"
            if let u = URL(string: s) {
                UIApplication.shared.open(u)
            }
        }
    }

    /// 「在地图中查看」：切到 App 内的地图页并选中该钓点
    static func allApps() -> [MapApp] { MapApp.allCases }
}
