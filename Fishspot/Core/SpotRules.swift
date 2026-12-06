import Foundation

/// 建点规则：与 `webapp/server.py` 里的 `haversine()` / `get_merge_meters()` / `spot_name_for()` 一一对应。
///
/// 两端必须是同一套阈值，否则会出现「App 以为归进了这个相册，服务端却另建一个」的鬼影钓点。
/// 半径不在客户端写死：`SyncService` 从 `/api/sync/rules` 取，取不到才用默认 500。
enum SpotRules {
    static let defaultMergeMeters = 500

    /// 与服务端同一公式：地球半径 6371000 米，结果四舍五入到整数米
    static func distanceMeters(_ lat1: Double, _ lng1: Double, _ lat2: Double, _ lng2: Double) -> Int {
        let r = 6_371_000.0
        let p1 = lat1 * .pi / 180
        let p2 = lat2 * .pi / 180
        let dphi = (lat2 - lat1) * .pi / 180
        let dlmb = (lng2 - lng1) * .pi / 180
        let a = pow(sin(dphi / 2), 2) + cos(p1) * cos(p2) * pow(sin(dlmb / 2), 2)
        return Int((2 * r * asin(sqrt(a))).rounded())
    }

    /// 兜底名称：服务端反向地理编码失败时用的也是「日期 + 钓点」这个格式
    static func fallbackName(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return "\(f.string(from: date)) 钓点"
    }

    /// 重名加序号，与服务端 `spot_name_for` 一致：`XX · 2`
    static func uniqueName(_ base: String, existing: [String]) -> String {
        let name = String(base.prefix(20))
        if !existing.contains(name) { return name }
        let stem = String(name.prefix(16))
        var n = 2
        while existing.contains("\(stem) · \(n)") { n += 1 }
        return "\(stem) · \(n)"
    }

    /// 临时名：老版本按日期兜底起的「2025-08-14 钓点」/「未定位 · 2025-08-14」。
    /// 地名一旦拿到就该换掉；用户自己起的名字（哪怕以「钓点」结尾）不能碰，所以只认日期格式。
    static func isProvisionalName(_ name: String) -> Bool {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 重名序号：先去掉尾巴上的「 · 2」
        if let r = s.range(of: #" · \d+$"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        if s.hasPrefix("未定位") { return true }
        guard s.hasSuffix(" 钓点") else { return false }
        let head = String(s.dropLast(" 钓点".count))
        return head.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }
}

/// 鱼种的输入与展示规则：一个鱼种就是一条干净的名字，带不进任何标点。
///
/// 服务端 `join_species()` 会用同一组分隔符再拆一遍（`、,，/;；空白`），
/// 所以这里多拆一次也不会与库里的写法打架。
enum SpeciesRules {
    /// 分隔符：顿号、中英文逗号、分号、斜杠、竖线、全角空格与常规空白
    private static let separators =
        CharacterSet(charactersIn: "、,，;；/|｜　 \n\t\r")

    /// 「鲫鱼、鲤鱼」→ ["鲫鱼","鲤鱼"]
    static func split(_ text: String?) -> [String] {
        guard let text = text, !text.isEmpty else { return [] }
        return text.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 把一组可能夹带标点的输入摊平成干净、去重的鱼种列表
    static func normalize(_ list: [String]) -> [String] {
        var out: [String] = []
        for raw in list {
            for name in split(raw) where !out.contains(name) {
                out.append(name)
            }
        }
        return out
    }

    /// 展示用一行文本：只用空格分隔，不带顿号之类的标点
    static func line(_ list: [String]) -> String {
        normalize(list).joined(separator: " ")
    }
}
