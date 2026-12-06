import AVFoundation
import Foundation
import ImageIO

/// 一张素材自带的定位与拍摄时间。
///
/// 只认「文件内嵌的」坐标，不用 App 当前位置：产品规则就是素材在哪儿拍的就算哪儿的钓点，
/// 也避免坐在家里导去年水库拍的照片时被错分到家门口。
struct GeoTag: Sendable {
    let lat: Double
    let lng: Double
    let shotAt: Date?
}

enum GeoReader {
    /// 读不到内嵌定位返回 nil（服务端同样会拒绝这种素材，这里提前给用户提示）
    static func read(_ url: URL, isVideo: Bool) async -> GeoTag? {
        isVideo ? await readVideo(url) : readPhoto(url)
    }

    // MARK: - 照片：EXIF

    private static func readPhoto(_ url: URL) -> GeoTag? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return nil
        }
        var lat: Double?
        var lng: Double?
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            if let v = gps[kCGImagePropertyGPSLatitude] as? Double {
                lat = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S" ? -v : v
            }
            if let v = gps[kCGImagePropertyGPSLongitude] as? Double {
                lng = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W" ? -v : v
            }
        }
        guard let la = lat, let ln = lng, !(la == 0 && ln == 0) else { return nil }
        var shot: Date?
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            shot = exifFormatter.date(from: s)
        }
        if shot == nil, let s = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            if let t = s[kCGImagePropertyTIFFDateTime] as? String { shot = exifFormatter.date(from: t) }
        }
        return GeoTag(lat: la, lng: ln, shotAt: shot)
    }

    // MARK: - 视频：QuickTime 定位元数据

    private static func readVideo(_ url: URL) async -> GeoTag? {
        let asset = AVURLAsset(url: url)
        var found: (Double, Double, Date?)?
        if let items = try? await asset.load(.metadata) {
            found = await scan(items)
        }
        // 少数机型把定位写在轨道元数据里，顶层没有就再扫一遍轨道
        if found == nil, let tracks = try? await asset.load(.tracks) {
            for track in tracks {
                if let items = try? await track.load(.metadata), let hit = await scan(items) {
                    found = hit
                    break
                }
            }
        }
        guard let f = found else { return nil }
        return GeoTag(lat: f.0, lng: f.1, shotAt: f.2)
    }

    private static func scan(_ items: [AVMetadataItem]) async -> (Double, Double, Date?)? {
        var lat: Double?
        var lng: Double?
        var shot: Date?
        for item in items {
            let ident = item.identifier?.rawValue ?? ""
            if ident.contains("location.ISO6709") || ident.contains("quicktime.location") {
                if let s = try? await item.load(.stringValue), let p = parseISO6709(s) {
                    lat = p.0
                    lng = p.1
                }
            } else if item.commonKey == .commonKeyCreationDate {
                if let s = try? await item.load(.stringValue) {
                    shot = isoFormatter.date(from: s) ?? isoPlainFormatter.date(from: s) ?? shot
                }
            }
        }
        guard let la = lat, let ln = lng, !(la == 0 && ln == 0) else { return nil }
        return (la, ln, shot)
    }

    /// `+30.2730+120.1006+011.228/` → (30.2730, 120.1006)
    /// 也兼容 `+3016.3833+12006.038/` 这种「度分」写法
    static func parseISO6709(_ raw: String) -> (Double, Double)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("/") { s.removeLast() }
        guard let re = try? NSRegularExpression(pattern: "[+-]\\d+(?:\\.\\d+)?") else { return nil }
        let all = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
        guard all.count >= 2 else { return nil }
        let nums: [Double] = all.prefix(2).compactMap { m in
            guard let r = Range(m.range, in: s) else { return nil }
            return Double(s[r])
        }
        guard nums.count == 2 else { return nil }
        var out: [Double] = []
        for v in nums {
            // 度分写法（整数部分超过 180/90）按 DDMM.MMMM 折算
            if abs(v) > 180 {
                let sign = v < 0 ? -1.0 : 1.0
                let a = abs(v)
                let deg = (a / 100).rounded(.down)
                out.append(sign * (deg + (a - deg * 100) / 60))
            } else {
                out.append(v)
            }
        }
        return (out[0], out[1])
    }

    // MARK: - 格式化器

    private static let exifFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoPlainFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return f
    }()
}
