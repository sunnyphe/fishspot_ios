import Foundation

// 服务端返回的是 snake_case / camelCase 混合，这里直接用 JSON 里的原始键名，
// 不做 keyDecodingStrategy 转换，避免两套命名来回映射出错。

struct Account: Codable, Identifiable, Equatable {
    let id: Int
    let name: String
    let phone: String
    let role: String
    let mustChangePwd: Int?
    let mediaToken: String?

    var isAdmin: Bool { role == "超级管理员" || role == "运营管理员" }
}

struct LoginResponse: Codable {
    let token: String
    let account: Account
    let autoName: Bool?
}

struct SmsSendResponse: Codable {
    let ok: Bool?
    let ttl: Int?
    let cooldown: Int?
    let debugCode: String?
}

struct MediaItem: Codable, Identifiable, Equatable {
    let id: Int
    let spot_id: Int?
    let kind: String
    let title: String?
    let shot_at: String?
    let lat: Double?
    let lng: Double?
    let species: String?
    let note: String?
    let duration: String?
    let star: Int?
    let storage_key: String?
    let thumb_key: String?
    let poster_key: String?
    let view_key: String?
    let play_key: String?

    var isVideo: Bool { kind == "video" }
    var starOn: Bool { (star ?? 0) == 1 }

    /// 服务端会把「没有的版本」返回成**空字符串**而不是 null
    /// （例如视频的 `thumb_key` 是 ""、图片的 `view_key` 偶尔是 ""）。
    /// 直接用 `a ?? b` 会拿到 "" 而不落到 b，导致详情页素材地址为空 → 加载失败。
    private func pick(_ keys: String?...) -> String? {
        for k in keys {
            if let k = k, !k.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return k }
        }
        return nil
    }

    /// 缩略图/封面（对应前端 mediaUrl）
    var thumbPath: String? { pick(thumb_key, poster_key, storage_key) }
    /// 浏览用地址：图片优先 EXIF 纠正版，视频优先转码版
    var viewPath: String? {
        if isVideo { return pick(play_key, storage_key) }
        return pick(view_key, thumb_key, storage_key)
    }
}

struct Spot: Codable, Identifiable, Equatable {
    let id: Int
    let name: String
    let lat: Double?
    let lng: Double?
    let place: String?
    let note: String?
    let star: Int?
    let itemCount: Int?
    let photoCount: Int?
    let videoCount: Int?
    let species: [String]?
    let hasVideo: Bool?
    let starredMedia: Int?
    let latest: String?
    let coverUrl: String?
    let media: [MediaItem]?

    var starOn: Bool { (star ?? 0) == 1 }
    var items: [MediaItem] { media ?? [] }
    var count: Int { itemCount ?? (media?.count ?? 0) }
    var speciesList: [String] { species ?? [] }
    var hasVideoFlag: Bool { hasVideo ?? false }
    var coordinate: (Double, Double)? {
        guard let la = lat, let ln = lng, la != 0, ln != 0 else { return nil }
        return (la, ln)
    }
}

struct SpeciesFacet: Codable, Identifiable, Equatable {
    let name: String
    let count: Int
    var id: String { name }
}

struct FacetsWrap: Codable {
    let species: [SpeciesFacet]
}

struct SpotsResponse: Codable {
    let spots: [Spot]
    let count: Int
    let facets: FacetsWrap?
}

struct CaptchaChallenge: Codable {
    let id: String
    let img: String
    let ttl: Int
    let tol: Double

    init(id: String, img: String, ttl: Int = 180, tol: Double = 28) {
        self.id = id
        self.img = img
        self.ttl = ttl
        self.tol = tol
    }

    private enum K: String, CodingKey { case id, img, ttl, tol }

    /// 容错解码：必填的只有 id 与 img，ttl/tol 缺失或类型变化都退回默认值。
    /// 老版本用默认合成解码，服务端字段类型一变整条验证就报「加载失败」。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        img = try c.decode(String.self, forKey: .img)
        if let t = try? c.decode(Int.self, forKey: .ttl) {
            ttl = t
        } else if let d = try? c.decode(Double.self, forKey: .ttl) {
            ttl = Int(d)
        } else {
            ttl = 180
        }
        if let d = try? c.decode(Double.self, forKey: .tol) {
            tol = d
        } else if let i = try? c.decode(Int.self, forKey: .tol) {
            tol = Double(i)
        } else {
            tol = 28
        }
    }
}

struct CaptchaResult: Codable {
    let ok: Bool
    let pass: String?
    let expired: Bool?
}

struct UploadResult: Codable {
    let file: String?
    let ok: Bool?
    let error: String?
    let duplicate: Bool?
    let spotName: String?
    let spotId: Int?
}

struct UploadResponse: Codable {
    let results: [UploadResult]
}
