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
    /// 服务端授予的会员资格（例如运营赠送给指定账号的会员）
    let member: Bool?
    /// 服务端会员方案：monthly / yearly，空字符串表示未指定方案
    let memberPlan: String?
    /// 曾经是会员但当前已到期/不再续费：仅保留已同步至云端素材的查看与下载
    let memberExpired: Bool?
    /// 会员到期时间（毫秒时间戳，0 表示不适用/后台手动开通）
    let memberExpiresAt: Int?

    var isAdmin: Bool { role == "超级管理员" || role == "运营管理员" }
    var isMemberAccount: Bool { member ?? false }
    var serverMemberPlan: String { memberPlan ?? "" }
    var serverMemberExpired: Bool { memberExpired ?? false }
    var serverMemberExpiresAt: Int { memberExpiresAt ?? 0 }
}

struct LoginResponse: Codable {
    let token: String
    let account: Account
    let autoName: Bool?
    /// 30 天内免滑块的本机信任凭证（服务端签发，可选兼容旧服务端）
    let deviceToken: String?
}

/// 公开分享链接：24 小时内有效，服务端生成 /s/{token} 分享页。
struct SpotShareLink: Decodable {
    let url: String
    let token: String?
    let expiresAt: Int?
    let expiresIn: Int?
}

/// `POST /api/shares` 的返回：轻量分享先返回链接与素材状态，
/// `pending` 的素材由 App 在后台转换/上传，分享页轮询后自动从模糊占位切到兼容版。
struct ShareCreateResponse: Decodable {
    let ok: Bool?
    let token: String
    let url: String
    let expiresAt: Int?
    let expiresIn: Int?
    let media: [ShareCreateMedia]?
}

struct ShareCreateMedia: Decodable {
    let uid: String
    let kind: String?
    let status: String?
}

/// `POST /api/share/{token}/import`（会员云端导入）的返回
struct ShareCloudImportResponse: Decodable {
    let ok: Bool?
    let duplicate: Bool?
    let spotId: Int?
    let spotUuid: String?
    let mediaCount: Int?
}

/// `GET /api/share/{token}/import`（App 私有导入数据，含坐标与素材原始兼容版 key）
struct ShareImportPayload: Decodable {
    struct ShareImportMedia: Decodable {
        let uid: String?
        let kind: String?
        let title: String?
        let shot_at: String?
        let lat: Double?
        let lng: Double?
        let species: [String]?
        let note: String?
        let duration: String?
        let star: Int?
        let status: String?
        let storage_key: String?
        let thumb_key: String?
        let view_key: String?
        let poster_key: String?
        let play_key: String?
    }
    struct SpotInfo: Decodable {
        let name: String?
        let lat: Double?
        let lng: Double?
        let place: String?
        let note: String?
        let species: [String]?
        let kind: String?
        let media: [ShareImportMedia]?
    }
    let ok: Bool?
    let token: String?
    let owner: String?
    let expiresAt: Int?
    let spot: SpotInfo?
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
    /// 跨端同步主键
    var uuid: String? = nil
    var updatedTs: Int? = 0
    /// 1 表示已软删除（本地只用于过滤，正常不会拿到）
    var is_deleted: Int? = 0

    /// 还没上传完成的素材：本机队列里的原片路径（照片和视频都直接用原片）
    var localPath: String? = nil
    /// 本机生成的封面图（照片降采样 / 视频首帧），网格、缩略条、播放器占位都用它
    var localPoster: String? = nil
    /// 队列状态说明（「待上传 42%」「已上传，正在同步」）；非空表示服务端还没有这条素材
    var localNote: String? = nil
    /// 队列进度 0–1
    var localProgress: Double? = nil
    /// 用户在 App 内手动调整的显示方向：rotation 0–3（顺时针 90° 倍数），flip 1 = 水平翻转
    var rotation: Int? = nil
    var flip: Int? = nil

    var isVideo: Bool { kind == "video" }
    var effectiveRotation: Int { MediaTransform.normalize(rotation) }
    var effectiveFlip: Bool { (flip ?? 0) != 0 }
    var hasOrientationEdit: Bool { !MediaTransform.isIdentity(rotation: rotation, flip: flip) }
    var starOn: Bool { (star ?? 0) == 1 }

    /// 列表标识：本地待上传素材的 id 是 0，用 id 当 key 会让多条撞在一起
    var key: String {
        if let u = uuid, !u.isEmpty { return u }
        return "id-\(id)"
    }

    /// 服务端还没有这条素材（还在队列里 / 刚传完等同步）
    var isLocalOnly: Bool { localNote != nil }

    /// 服务端会把「没有的版本」返回成**空字符串**而不是 null
    /// （例如视频的 `thumb_key` 是 ""、图片的 `view_key` 偶尔是 ""）。
    /// 直接用 `a ?? b` 会拿到 "" 而不落到 b，导致详情页素材地址为空 → 加载失败。
    private func pick(_ keys: String?...) -> String? {
        for k in keys {
            if let k = k, !k.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return k }
        }
        return nil
    }

    /// 缩略图/封面（对应前端 mediaUrl）。
    /// 视频不拿原片兜底：`.mov`/`.mp4` 解不出 UIImage，只会显示「图片解析失败」。
    var thumbPath: String? {
        if isVideo { return pick(thumb_key, poster_key) }
        return pick(thumb_key, poster_key, storage_key)
    }
    /// 浏览用地址：图片优先 EXIF 纠正版；视频优先转码版。
    /// 视频的 `play_key` 由服务端后台转码补上，刚传完那一刻还是空的——
    /// 这时必须退到原片（`storage_key`），否则详情页会显示「没有可播放的视频」。
    var viewPath: String? {
        if isVideo { return pick(play_key, view_key, storage_key) }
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
    /// 跨端同步主键：服务端分配的全局 UUID，名称/坐标都不参与匹配
    var uuid: String? = nil
    /// 服务端权威修改时间（毫秒）；本地时间只用于展示
    var updatedTs: Int? = 0
    /// 相册类型：空 = 普通钓点，"nogps" = 「无定位照片/视频」。
    /// 可选是为了让老缓存（没有这个字段）还能解码，否则整份快照会被丢掉。
    var kind: String? = nil

    /// 无定位相册：置底、不参与排序、不显示定位与导航
    var isNoGps: Bool { (kind ?? "") == SpotRules.noGpsKind }

    var starOn: Bool { (star ?? 0) == 1 }

    /// 列表与转场的标识：本地刚建、还没被服务端确认的钓点 id 是 0，
    /// 拿 id 当 key 会让多条新记录撞在一起（ForEach 重复 id、几何动画串台）
    var key: String {
        if let u = uuid, !u.isEmpty { return u }
        return "id-\(id)"
    }

    /// 「星标」筛选与排序的口径：钓点本身星标，或其中素材被星标
    var isStarred: Bool { starOn || ((starredMedia ?? 0) > 0) }
    var items: [MediaItem] { media ?? [] }
    var count: Int { itemCount ?? (media?.count ?? 0) }
    /// 鱼种列表：老数据里可能存着「鲫鱼、鲤鱼」这种带标点的一整串，这里统一拆干净
    var speciesList: [String] { SpeciesRules.normalize(species ?? []) }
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
    let deviceToken: String?
}

struct UploadResult: Codable {
    let file: String?
    let ok: Bool?
    let error: String?
    let duplicate: Bool?
    let spotName: String?
    let spotId: Int?
    /// 服务端最终落在哪个钓点、哪条素材（本地建点/本地素材 uuid 会被原样沿用）
    let spotUuid: String?
    let mediaUuid: String?
    let createdNew: Bool?
    let hasGps: Bool?
    let gpsMissing: Bool?
}

struct UploadResponse: Codable {
    let results: [UploadResult]
}

// MARK: - 分片上传（断点续传）

/// `/api/upload/resumable/init` 的返回
struct ResumableSession: Codable {
    let uploadId: String
    let chunkSize: Int
    let totalChunks: Int
    let received: [Int]?
}

/// `/api/upload/resumable/{id}` 的返回：`status` 为 uploading / processing / completed
struct ResumableState: Codable {
    let uploadId: String
    let status: String
    let totalChunks: Int
    let chunkSize: Int
    let received: [Int]?
    let derivatives: [String]?
    let derivativeSizes: [String: Int]?
    let result: UploadResult?
}

/// 单个分片 PUT 的返回
struct ResumableAck: Codable {
    let uploadId: String?
    let received: [Int]?
    let totalChunks: Int?
}

/// `/complete` 的返回
struct ResumableDone: Codable {
    let status: String?
    let result: UploadResult?
}

// MARK: - 直传 OSS（生产环境）

struct DirectDerivativeInfo: Codable {
    let kind: String
    let key: String?
    let contentType: String?
}

struct DirectSession: Codable {
    let uploadId: String
    let chunkSize: Int
    let totalChunks: Int
    let received: [Int]?
    let key: String?
    let derivatives: [DirectDerivativeInfo]?
}

struct DirectState: Codable {
    let uploadId: String
    let status: String
    let totalChunks: Int
    let chunkSize: Int
    let received: [Int]?
    let derivatives: [String]?
    let result: UploadResult?
}

struct DirectDone: Codable {
    let status: String?
    let result: UploadResult?
}

struct DirectPutURL: Codable {
    let url: String
    let contentType: String?
    let key: String?
    let expires: Int?
}

// MARK: - 鱼种与排序

struct SpeciesItem: Codable, Identifiable, Equatable {
    let name: String
    let count: Int?
    let used: Bool?
    var id: String { name }
    var isUsed: Bool { used ?? false }
}

struct SpeciesSuggestions: Codable {
    let items: [SpeciesItem]
}

/// 相册排序，与网页 `.filter-bar select[data-sort]` 的三项一致
enum SpotSort: String, CaseIterable, Identifiable {
    case latest, items, star

    var id: String { rawValue }

    var label: String {
        switch self {
        case .latest: return "最近拍摄"
        case .items: return "素材最多"
        case .star: return "星标优先"
        }
    }
}

/// 微调素材坐标的返回：超出阈值时服务端会把这条素材拆到新钓点
struct MoveMediaResponse: Codable {
    let ok: Bool?
    let split: Bool?
    /// 钓点里只有这一条素材时服务端不拆，直接整体挪钓点
    let moved: Bool?
    let newSpotId: Int?
    let newSpotName: String?
    let distance: Double?
    let spotLat: Double?
    let spotLng: Double?
}

/// 删除单条素材的返回：钓点可能因为删空而被一并回收
struct DeleteMediaResponse: Codable {
    let ok: Bool?
    let spotId: Int?
    let spotDeleted: Bool?
}

// MARK: - 局部更新（避免每次小改动都整表重拉）

extension Spot {
    func with(star: Int? = nil, name: String? = nil, note: String? = nil,
              species: [String]? = nil, media: [MediaItem]? = nil) -> Spot {
        Spot(
            id: id,
            name: name ?? self.name,
            lat: lat,
            lng: lng,
            place: place,
            note: note ?? self.note,
            star: star ?? self.star,
            itemCount: itemCount,
            photoCount: photoCount,
            videoCount: videoCount,
            species: species ?? self.species,
            hasVideo: hasVideo,
            starredMedia: starredMedia,
            latest: latest,
            coverUrl: coverUrl,
            media: media ?? self.media,
            uuid: uuid,
            updatedTs: updatedTs,
            // kind 必须原样带上：漏掉它会让「无定位照片/视频」在本地改名/加星后
            // 变回普通钓点，跑到地图上去
            kind: kind
        )
    }
}

extension MediaItem {
    func with(star: Int? = nil, title: String? = nil, note: String? = nil, species: String? = nil) -> MediaItem {
        MediaItem(
            id: id,
            spot_id: spot_id,
            kind: kind,
            title: title ?? self.title,
            shot_at: shot_at,
            lat: lat,
            lng: lng,
            species: species ?? self.species,
            note: note ?? self.note,
            duration: duration,
            star: star ?? self.star,
            storage_key: storage_key,
            thumb_key: thumb_key,
            poster_key: poster_key,
            view_key: view_key,
            play_key: play_key,
            uuid: uuid,
            updatedTs: updatedTs,
            is_deleted: is_deleted,
            localPath: localPath,
            localPoster: localPoster,
            localNote: localNote,
            localProgress: localProgress,
            rotation: rotation,
            flip: flip
        )
    }
}
