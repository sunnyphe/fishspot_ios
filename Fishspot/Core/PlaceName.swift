import Foundation

/// 一个位置的「地名」：与服务端 `/api/geo/reverse` 同源（区 + 街道）。
struct PlaceInfo: Codable, Equatable {
    var name: String = ""
    var place: String = ""
}

/// 导入素材后要「立刻」把相册名定成地名，所以这里做了两层：
///
/// 1. **本地缓存**（按约 110 米网格）：同一片水域第二次导入、或者断网，都能瞬间拿到；
/// 2. **服务端逆地理**：名字口径与服务端入库时完全一致（`region_base_name`：区+街道），
///    App 不自己拼字符串，两端就不会出现「临安区玲珑街道」和「玲珑街道」两种写法。
///
/// 都拿不到就退回「日期 + 钓点」，这与服务端逆地理失败时的兜底格式相同。
enum PlaceResolver {
    /// 缓存网格：3 位小数 ≈ 110 米（归并半径 500 米内基本都是同一个街道）
    private static let decimals = 3

    /// 逆地理失败后沉默一段时间：一批 20 条素材不能每条都等一次超时
    private static let cooldown: TimeInterval = 20
    private static var cooldownUntil: Date?

    private static let storeURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("FishspotSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("places.json")
    }()

    private static var cache: [String: PlaceInfo] = loadCache()

    private static func key(_ lat: Double, _ lng: Double) -> String {
        String(format: "%.\(decimals)f,%.\(decimals)f", lat, lng)
    }

    /// 只看本地缓存，不碰网络
    static func cached(lat: Double, lng: Double) -> PlaceInfo? {
        guard let info = cache[key(lat, lng)], !info.name.isEmpty else { return nil }
        return info
    }

    /// 缓存优先，其次问服务端。任意一步失败返回 nil（调用方用日期兜底）。
    static func fetch(lat: Double, lng: Double) async -> PlaceInfo? {
        if let hit = cached(lat: lat, lng: lng) { return hit }
        if let until = cooldownUntil, until > Date() { return nil }
        guard let info = try? await APIClient.shared.placeInfo(lat: lat, lng: lng),
              !info.name.isEmpty else {
            cooldownUntil = Date().addingTimeInterval(cooldown)
            return nil
        }
        cooldownUntil = nil
        cache[key(lat, lng)] = info
        saveCache()
        return info
    }

    // MARK: - 落盘

    /// 清掉失败冷却。批量导入时一批请求可能整批失败，冷却会把后面的重试也挡住，
    /// 那些用日期兜底的钓点就再也改不回来了。
    static func clearCooldown() {
        cooldownUntil = nil
    }

    private static func loadCache() -> [String: PlaceInfo] {
        guard let data = try? Data(contentsOf: storeURL),
              let map = try? JSONDecoder().decode([String: PlaceInfo].self, from: data) else {
            return [:]
        }
        return map
    }

    private static func saveCache() {
        // 地名不会变，缓存只增不减；超过 1500 条就丢掉一半最老的键，避免无限长大
        if cache.count > 1500 {
            let drop = Array(cache.keys.prefix(cache.count - 800))
            for k in drop { cache.removeValue(forKey: k) }
        }
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
