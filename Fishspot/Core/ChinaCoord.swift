import Foundation
import CoreLocation

/// 中国大地坐标系纠偏：WGS-84 ↔ GCJ-02
///
/// 为什么必须有这个文件：
///   视频/照片内嵌的 GPS（ISO6709、EXIF）是 **WGS-84** 原始坐标；
///   而中国大陆的底图（Apple 地图、高德、腾讯）用的是 **GCJ-02**（火星坐标），
///   两者在浙江一带相差约 500 米。把 WGS-84 坐标直接丢给 MKMapView，
///   大头针就会落在真实位置西北约 527 米的林子里——水塘边的钓点显示在山里。
///
/// 约定（全项目统一）：
///   * 模型、数据库、同步、服务端一律用 **WGS-84**；
///   * 只有在「把坐标交给地图」时转成 GCJ-02，从地图读回时转回 WGS-84。
///   * CLLocationManager 在中国大陆返回的已经是 GCJ-02，不要再转一次。
enum ChinaCoord {

    /// 粗略判断是否在中国境外。境外不做偏移，否则会把坐标算坏。
    static func isOutOfChina(_ lat: Double, _ lng: Double) -> Bool {
        guard lng > 72.004, lng < 137.8347, lat > 0.8293, lat < 55.8271 else { return true }
        return false
    }

    private static let a = 6378245.0                       // 克拉索夫斯基椭球长半轴
    private static let ee = 0.00669342162296594323         // 第一偏心率平方

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLng(_ x: Double, _ y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }

    /// WGS-84 → GCJ-02（显示的坐标）
    static func wgs2gcj(_ lat: Double, _ lng: Double) -> (Double, Double) {
        if isOutOfChina(lat, lng) { return (lat, lng) }
        var dLat = transformLat(lng - 105.0, lat - 35.0)
        var dLng = transformLng(lng - 105.0, lat - 35.0)
        let radLat = lat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLng = (dLng * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (lat + dLat, lng + dLng)
    }

    /// GCJ-02 → WGS-84（落库的坐标）。
    /// 用迭代反解，精度到 1e-7 度（约 1 厘米），比常见的「一次粗略减法」稳。
    static func gcj2wgs(_ lat: Double, _ lng: Double) -> (Double, Double) {
        if isOutOfChina(lat, lng) { return (lat, lng) }
        var wLat = lat
        var wLng = lng
        for _ in 0..<3 {
            let (gLat, gLng) = wgs2gcj(wLat, wLng)
            wLat += lat - gLat
            wLng += lng - gLng
        }
        return (wLat, wLng)
    }

    /// GCJ-02 → BD-09（百度地图坐标）
    static func gcj2bd(_ lat: Double, _ lng: Double) -> (Double, Double) {
        if isOutOfChina(lat, lng) { return (lat, lng) }
        let x = lng
        let y = lat
        let z = sqrt(x * x + y * y) + 0.00002 * sin(y * .pi * 3000.0 / 180.0)
        let theta = atan2(y, x) + 0.000003 * cos(x * .pi * 3000.0 / 180.0)
        let bdLng = z * cos(theta) + 0.0065
        let bdLat = z * sin(theta) + 0.006
        return (bdLat, bdLng)
    }

    /// WGS-84 → BD-09（交给百度地图导航时用）
    static func wgs2bd(_ lat: Double, _ lng: Double) -> (Double, Double) {
        let (gLat, gLng) = wgs2gcj(lat, lng)
        return gcj2bd(gLat, gLng)
    }

    // MARK: - CLLocationCoordinate2D 便捷入口

    /// 交给地图前调用
    static func toMap(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let (lat, lng) = wgs2gcj(c.latitude, c.longitude)
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    static func toMap(lat: Double, lng: Double) -> CLLocationCoordinate2D {
        let (la, ln) = wgs2gcj(lat, lng)
        return CLLocationCoordinate2D(latitude: la, longitude: ln)
    }

    /// 从地图读回时调用（拖动大头针、点击地图）
    static func fromMap(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let (lat, lng) = gcj2wgs(c.latitude, c.longitude)
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    /// 本机定位：CLLocationManager 在中国大陆返回的已经是 GCJ-02，
    /// 若要继续走「内部按 WGS 处理」的通道，先折算回 WGS-84。
    static func wgsFromDevice(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        fromMap(c)
    }
}
