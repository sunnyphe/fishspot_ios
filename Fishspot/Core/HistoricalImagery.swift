import Foundation
import MapKit
import UIKit

/// 天地图省级多时相历史影像接入。
///
/// 已开通：湖北省（hubei.tianditu.gov.cn），ArcGIS REST MapServer 地理坐标系
/// EPSG:4490（等经纬度瓦片，原点 -180,90，256px）。
/// 其他省份审核通过后，在这里按 `TileSource` 扩展即可，上层渲染不用改。
enum HistoricalImagery {
    struct YearInfo: Identifiable, Equatable {
        let year: Int
        /// 该年份公开可用的最大瓦片级别（超过会 404，需按年份钳制）
        let maxLevel: Int
        var id: Int { year }
    }

    /// 湖北省已确认可匿名访问的年份与最大级别
    static let hubeiYears: [YearInfo] = [
        YearInfo(year: 2016, maxLevel: 17),
        YearInfo(year: 2019, maxLevel: 18),
        YearInfo(year: 2020, maxLevel: 17),
        YearInfo(year: 2021, maxLevel: 17),
        YearInfo(year: 2022, maxLevel: 18),
        YearInfo(year: 2023, maxLevel: 18),
        YearInfo(year: 2024, maxLevel: 18),
        YearInfo(year: 2025, maxLevel: 18),
    ]

    static let availableYears: [Int] = hubeiYears.map(\.year)

    static func maxLevel(for year: Int) -> Int {
        hubeiYears.first(where: { $0.year == year })?.maxLevel ?? 18
    }

    static func yearTitle(_ year: Int) -> String { "\(year)" }

    /// 某年是否有部分区域缺图（2025 只覆盖了湖北部分区域）
    static func isPartialCoverage(_ year: Int) -> Bool { year == 2025 }

    /// 瓦片经纬度跨度：级别 0 为全球一张；级别 >=1 为 360 / 2^level。
    /// 注意不能直接拿 level0 分辨率连续除 2（天地图 LOD 在 0→1 处不是严格一半）。
    static func tileDegrees(level: Int) -> Double {
        guard level > 0 else { return 360.0 }
        return 360.0 / Double(1 << level)
    }

    static func tileGrid(level: Int) -> (cols: Int, rows: Int) {
        guard level > 0 else { return (1, 1) }
        return (1 << level, 1 << (level - 1))
    }

    /// 标准 ArcGIS 地理瓦片 URL
    static func tileURL(year: Int, level: Int, row: Int, col: Int) -> URL? {
        guard availableYears.contains(year), level >= 0, level <= maxLevel(for: year) else { return nil }
        let grid = tileGrid(level: level)
        guard row >= 0, row < grid.rows, col >= 0, col < grid.cols else { return nil }
        return URL(string: "https://hubei.tianditu.gov.cn/map-service-1/IMG_\(year)/MapServer/tile/\(level)/\(row)/\(col)")
    }

    /// 经纬度 → 瓦片行列
    static func tile(lat: Double, lng: Double, level: Int) -> (row: Int, col: Int) {
        let grid = tileGrid(level: level)
        guard level > 0 else { return (0, 0) }
        let deg = tileDegrees(level: level)
        let col = Int(floor((lng + 180.0) / deg))
        let row = Int(floor((90.0 - lat) / deg))
        return (min(max(row, 0), grid.rows - 1), min(max(col, 0), grid.cols - 1))
    }

    static func tileBounds(level: Int, row: Int, col: Int) -> (minLat: Double, maxLat: Double, minLng: Double, maxLng: Double) {
        let deg = tileDegrees(level: level)
        let minLng = -180.0 + Double(col) * deg
        let maxLat = 90.0 - Double(row) * deg
        return (maxLat - deg, maxLat, minLng, minLng + deg)
    }

    static func mapRect(level: Int, row: Int, col: Int) -> MKMapRect {
        let b = tileBounds(level: level, row: row, col: col)
        let latTop = min(85.05112878, max(-85.05112878, b.maxLat))
        let latBottom = min(85.05112878, max(-85.05112878, b.minLat))
        let lngLeft = min(180.0, max(-180.0, b.minLng))
        let lngRight = min(180.0, max(-180.0, b.maxLng))
        let nw = MKMapPoint(CLLocationCoordinate2D(latitude: latTop, longitude: lngLeft))
        let se = MKMapPoint(CLLocationCoordinate2D(latitude: latBottom, longitude: lngRight))
        return MKMapRect(x: nw.x, y: nw.y,
                         width: max(0, se.x - nw.x),
                         height: max(0, se.y - nw.y))
    }
}

/// 整张地图范围的历史影像瓦片图层（一次只画一个年份）
final class HistoricalTileOverlay: NSObject, MKOverlay {
    let year: Int
    let coordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect: MKMapRect = .world

    init(year: Int) {
        self.year = year
        super.init()
    }
}

final class HistoricalTileRenderer: MKOverlayRenderer {
    private let year: Int
    private let imageCache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let stateLock = NSLock()
    private var inFlight: Set<String> = []
    private var failed: Set<String> = []
    private var attempts: [String: Int] = [:]

    /// 地图瓦片请求失败最多重试次数（404 / 空白图不重试）
    private let maxAttempts = 2

    override init(overlay: MKOverlay) {
        self.year = (overlay as? HistoricalTileOverlay)?.year ?? HistoricalImagery.availableYears.last ?? 2024
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: config)
        super.init(overlay: overlay)
        imageCache.totalCostLimit = 64 * 1024 * 1024
        imageCache.countLimit = 512
    }

    deinit {
        session.invalidateAndCancel()
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        // 先铺深色底：缺图 / 未加载 / 2025 未覆盖区域不露底图，避免和 WGS 标注错位
        let drawRect = rect(for: mapRect)
        context.saveGState()
        context.setFillColor(UIColor(red: 0.08, green: 0.09, blue: 0.10, alpha: 1).cgColor)
        context.fill(drawRect)
        context.restoreGState()

        let maxLevel = HistoricalImagery.maxLevel(for: year)
        let rawZ = Int((log2(Double(max(zoomScale, 1e-9))) + 20.0).rounded())
        let level = max(0, min(rawZ, maxLevel))
        guard let range = tileRange(for: mapRect, level: level) else { return }

        for row in range.rows {
            for col in range.cols {
                let tileMapRect = HistoricalImagery.mapRect(level: level, row: row, col: col)
                guard tileMapRect.intersects(mapRect) else { continue }
                let key = "\(year)/\(level)/\(row)/\(col)"
                if let image = imageCache.object(forKey: key as NSString) {
                    let r = rect(for: tileMapRect)
                    guard r.width > 0, r.height > 0 else { continue }
                    UIGraphicsPushContext(context)
                    image.draw(in: r)
                    UIGraphicsPopContext()
                } else if let url = HistoricalImagery.tileURL(year: year, level: level, row: row, col: col) {
                    requestTile(key: key, url: url)
                }
            }
        }
    }

    private func tileRange(for mapRect: MKMapRect, level: Int) -> (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        let grid = HistoricalImagery.tileGrid(level: level)
        guard level > 0 else { return (0...0, 0...0) }
        let deg = HistoricalImagery.tileDegrees(level: level)
        let nw = MKMapPoint(x: mapRect.minX, y: mapRect.minY).coordinate
        let se = MKMapPoint(x: mapRect.maxX, y: mapRect.maxY).coordinate
        let colMin = max(0, min(grid.cols - 1, Int(floor((nw.longitude + 180.0) / deg))))
        let colMax = max(0, min(grid.cols - 1, Int(floor((se.longitude + 180.0) / deg))))
        let rowMin = max(0, min(grid.rows - 1, Int(floor((90.0 - nw.latitude) / deg))))
        let rowMax = max(0, min(grid.rows - 1, Int(floor((90.0 - se.latitude) / deg))))
        guard colMax >= colMin, rowMax >= rowMin else { return nil }
        // 极端情况下视野跨度过大时限制单次绘制量
        let count = (colMax - colMin + 1) * (rowMax - rowMin + 1)
        if count > 400 { return nil }
        return (rowMin...rowMax, colMin...colMax)
    }

    private func requestTile(key: String, url: URL) {
        stateLock.lock()
        if failed.contains(key) || inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://hubei.tianditu.gov.cn/", forHTTPHeaderField: "Referer")
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var image: UIImage?
            if error == nil, status == 200, let data, !data.isEmpty {
                image = UIImage(data: data)
            }
            let notFound = status == 404 || status == 403 || status == 204
            self.stateLock.lock()
            self.inFlight.remove(key)
            if let image {
                self.attempts.removeValue(forKey: key)
                self.imageCache.setObject(image, forKey: key as NSString, cost: data?.count ?? 0)
            } else {
                let n = (self.attempts[key] ?? 0) + 1
                self.attempts[key] = n
                if notFound || n >= self.maxAttempts {
                    self.failed.insert(key)
                }
            }
            self.stateLock.unlock()

            if image != nil {
                DispatchQueue.main.async { [weak self] in
                    self?.setNeedsDisplay()
                }
            }
        }.resume()
    }
}
