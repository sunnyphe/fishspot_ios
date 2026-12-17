import Foundation

/// 一个位置的「地名」：完全由服务端 `/api/geo/reverse` 返回（桥 > 水域 > 区+街道）。
struct PlaceInfo: Codable, Equatable {
    var name: String = ""
    var place: String = ""
}

/// 钓点命名只从服务端取结果，客户端不再缓存/推导命名算法。
///
/// 流程：本地先用日期生成临时钓点名 → 异步请求服务端检索地名 → 返回后改名；
/// 查询期间界面在钓点名称右下角显示「查询钓点……」。
enum PlaceResolver {
    /// 请求服务端地名算法。失败返回 nil，由调用方保留日期临时名并稍后重试。
    static func fetch(lat: Double, lng: Double) async -> PlaceInfo? {
        guard let info = try? await APIClient.shared.placeInfo(lat: lat, lng: lng),
              !info.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return info
    }
}
