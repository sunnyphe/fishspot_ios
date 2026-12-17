import Foundation
import UIKit

/// 导航去哪个 App：高德 / 百度 / 腾讯 / 苹果。
enum MapApp: String, CaseIterable, Identifiable {
    case amap
    case baidu
    case tencent
    case apple

    var id: String { rawValue }

    var title: String {
        switch self {
        case .amap: return "高德地图"
        case .baidu: return "百度地图"
        case .tencent: return "腾讯地图"
        case .apple: return "苹果地图"
        }
    }

    var icon: String {
        switch self {
        case .amap: return "location.north.circle"
        case .baidu: return "location.circle"
        case .tencent: return "paperplane.circle"
        case .apple: return "map"
        }
    }
}

enum MapLauncher {
    /// 唤起导航。先尝试各家 App 的 URL Scheme（需要在 Info.plist 登记
    /// LSApplicationQueriesSchemes 才能 canOpenURL 探测），没装就退到 H5 导航页。
    static func navigate(_ app: MapApp, lat: Double, lng: Double, name: String) {
        let label = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        // 库里存 WGS-84；高德/腾讯/苹果按 GCJ-02 解析，百度按 BD-09 解析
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

        case .baidu:
            let (bdLat, bdLng) = ChinaCoord.gcj2bd(gLat, gLng)
            let destination = "latlng:\(bdLat),\(bdLng)|name:\(name)"
            if let u = buildURL(scheme: "baidumap", host: "map", path: "/direction", items: [
                URLQueryItem(name: "origin", value: "我的位置"),
                URLQueryItem(name: "destination", value: destination),
                URLQueryItem(name: "coord_type", value: "bd09ll"),
                URLQueryItem(name: "mode", value: "driving"),
                URLQueryItem(name: "src", value: "ios.fishspot"),
            ]), UIApplication.shared.canOpenURL(u) {
                UIApplication.shared.open(u)
                return
            }
            if let u = buildURL(scheme: "https", host: "api.map.baidu.com", path: "/direction", items: [
                URLQueryItem(name: "origin", value: "我的位置"),
                URLQueryItem(name: "destination", value: destination),
                URLQueryItem(name: "mode", value: "driving"),
                URLQueryItem(name: "region", value: "全国"),
                URLQueryItem(name: "output", value: "html"),
                URLQueryItem(name: "coord_type", value: "bd09ll"),
                URLQueryItem(name: "src", value: "webapp.fishspot"),
            ]) {
                UIApplication.shared.open(u)
            }

        case .tencent:
            if let u = buildURL(scheme: "qqmap", host: "map", path: "/routeplan", items: [
                URLQueryItem(name: "type", value: "drive"),
                URLQueryItem(name: "fromcoord", value: "CurrentLocation"),
                URLQueryItem(name: "to", value: name),
                URLQueryItem(name: "tocoord", value: "\(gLat),\(gLng)"),
                URLQueryItem(name: "coord_type", value: "1"),
                URLQueryItem(name: "policy", value: "1"),
                URLQueryItem(name: "referer", value: "fishspot"),
            ]), UIApplication.shared.canOpenURL(u) {
                UIApplication.shared.open(u)
                return
            }
            if let u = buildURL(scheme: "https", host: "apis.map.qq.com", path: "/uri/v1/routeplan", items: [
                URLQueryItem(name: "type", value: "drive"),
                URLQueryItem(name: "from", value: "我的位置"),
                URLQueryItem(name: "fromcoord", value: "CurrentLocation"),
                URLQueryItem(name: "to", value: name),
                URLQueryItem(name: "tocoord", value: "\(gLat),\(gLng)"),
                URLQueryItem(name: "policy", value: "1"),
                URLQueryItem(name: "referer", value: "fishspot"),
            ]) {
                UIApplication.shared.open(u)
            }

        case .apple:
            let s = "http://maps.apple.com/?daddr=\(gLat),\(gLng)&dirflg=d&q=\(label)"
            if let u = URL(string: s) {
                UIApplication.shared.open(u)
            }
        }
    }

    private static func buildURL(scheme: String, host: String, path: String,
                                 items: [URLQueryItem]) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.path = path
        c.queryItems = items
        return c.url
    }

    /// 「在地图中查看」：切到 App 内的地图页并选中该钓点
    static func allApps() -> [MapApp] { MapApp.allCases }
}
