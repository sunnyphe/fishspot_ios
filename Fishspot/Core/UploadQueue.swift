import Foundation

/// 一条上传任务 = 用户选中的一个照片/视频。
///
/// 只要任务没结束，原始文件就一直留在 App 沙盒的 `FishspotUploadQueue/` 里，
/// 任务清单（`tasks-<accountId>.json`）也会在每次变化后落盘。
/// 所以进程被系统杀掉、用户手动划掉 App、地铁里断网，都不会丢任务：
/// 下次启动读到未完成的任务，凭 `uploadId` + `received` 只补没传到的分片。
struct UploadTask: Identifiable, Codable, Equatable {
    enum Status: String, Codable {
        case queued        // 已入队，还没开始
        case uploading     // 正在传分片
        case waiting       // 暂停/断网，等续传（回到前台或手动重试）
        case processing    // 分片传完，服务端在合并、抽 GPS、生成缩略图
        case ok
        case duplicate     // 同一原片之前传过，服务端跳过
        case failed        // 确定性失败（格式不支持、超限、文件丢了）

        var isFinished: Bool { self == .ok || self == .duplicate || self == .failed }
    }

    let id: String
    /// 上传给服务端的文件名（`<uuid>.<ext>`），一旦开局就固定，续传必须一致
    var name: String
    var displayName: String
    var ext: String
    var size: Int
    var mime: String
    var isVideo: Bool
    var species: String
    var note: String
    /// 本地建好/匹配好的钓点（nil = 交给服务端按坐标归并）
    var spotUuid: String?
    /// 素材自带的拍摄时间（EXIF / 视频元数据）；服务端也会自己抽一次，
    /// 这里存是为了「还没上传」时相册里就能按拍摄时间排序、显示日期
    var shotAt: Date?
    /// 本地给这条素材分配的 uuid，服务端会原样使用。
    /// 必须是可选：v1.4 及更早的清单没有这个字段，非可选会整份解码失败（等于丢任务）
    var mediaUuid: String?
    /// 允许服务端接收没有坐标的素材（用户在导入页确认过「照样导入」）。
    /// 同样必须是可选：老清单没有这个键。
    var allowNoGps: Bool?
    /// 素材坐标（WGS-84）：本机生成处理结果后随元数据一起上报，服务端不再解析 EXIF/视频定位
    var lat: Double?
    var lng: Double?
    /// 来源系统相册资源的唯一编号（重新导入时识别「已有」用）
    var sourceAssetId: String?
    var accountId: Int
    /// 服务端会话 id；为空表示还没 init
    var uploadId: String?
    var chunkSize: Int
    var totalChunks: Int
    /// 服务端已确认收到的分片序号，续传时只补差集
    var received: [Int]
    var status: Status
    var progress: Double
    var message: String
    var spotName: String
    var attempts: Int
    var createdAt: Date
    var updatedAt: Date
    /// 编辑照片方向（可选保证老任务清单仍可解码）
    var rotation: Int? = nil
    var flip: Int? = nil
    /// 是否使用 OSS 直传会话（nil/false = 旧版 ECS 分片上传；可选保证老清单可解码）
    var directUpload: Bool? = nil
    /// 直传会话里已经上传完成的衍生文件类型（thumb/view/poster/play）
    var uploadedDerivatives: [String]? = nil

    var isFinished: Bool { status.isFinished }
    var isPending: Bool { !status.isFinished }

    var statusText: String {
        switch status {
        case .queued: return "等待"
        case .uploading: return "\(Int((progress * 100).rounded()))%"
        case .waiting: return "待续传"
        case .processing: return "处理中"
        case .ok: return "完成"
        case .duplicate: return "已存在"
        case .failed: return "失败"
        }
    }

    static func make(id: String, name: String, displayName: String, ext: String,
                     size: Int, mime: String, isVideo: Bool,
                     species: String, note: String, accountId: Int,
                     spotUuid: String? = nil, shotAt: Date? = nil, mediaUuid: String = "",
                     allowNoGps: Bool = false, lat: Double? = nil, lng: Double? = nil,
                     sourceAssetId: String? = nil) -> UploadTask {
        let now = Date()
        return UploadTask(
            id: id, name: name, displayName: displayName, ext: ext, size: size,
            mime: mime, isVideo: isVideo, species: species, note: note,
            spotUuid: spotUuid, shotAt: shotAt,
            mediaUuid: mediaUuid.isEmpty
                ? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                : mediaUuid,
            allowNoGps: allowNoGps,
            lat: lat, lng: lng,
            sourceAssetId: sourceAssetId,
            accountId: accountId, uploadId: nil, chunkSize: 0, totalChunks: 0,
            received: [], status: .queued, progress: 0, message: "", spotName: "",
            attempts: 0, createdAt: now, updatedAt: now
        )
    }
}

/// 队列里的一条素材在相册里的样子。
///
/// 服务端还没有这条记录时（还在排队 / 刚传完等同步），相册与详情页就靠它渲染：
/// 照片直接看本机封面、视频直接播本机原片，全程不等上传完成。
struct LocalTaskMedia {
    let uuid: String
    let isVideo: Bool
    let title: String
    let shotAt: Date?
    let createdAt: Date
    /// 本机原片；上传完成后队列会把它删掉，此时为 nil
    let fileURL: URL?
    /// 本机封面图路径
    let posterPath: String?
    let status: UploadTask.Status
    let progress: Double
    let rotation: Int?
    let flip: Int?
}

/// 任务的持久化：清单用 JSON，素材原文件按 `<taskID>.<ext>` 存同一个目录。
/// 按账号分文件，换账号登录时不会把别人的任务续传上去。
final class UploadStore {
    static let shared = UploadStore()

    private let fm = FileManager.default
    private let root: URL
    private let lock = DispatchQueue(label: "com.pheapp.fishspot.upload-store")

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        root = base.appendingPathComponent("FishspotUploadQueue", isDirectory: true)
        var dir = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// 队列目录（供「本地缓存」按账号统计/清理）
    var directoryURL: URL { root }

    private func manifestURL(_ accountId: Int) -> URL {
        root.appendingPathComponent("tasks-\(accountId).json")
    }

    func payloadURL(taskID: String, ext: String) -> URL {
        root.appendingPathComponent("\(taskID).\(ext)")
    }

    func payloadURL(_ task: UploadTask) -> URL {
        payloadURL(taskID: task.id, ext: task.ext)
    }

    // MARK: - 清单

    func load(accountId: Int) -> [UploadTask] {
        lock.sync {
            guard let data = try? Data(contentsOf: manifestURL(accountId)) else { return [] }
            return (try? JSONDecoder().decode([UploadTask].self, from: data)) ?? []
        }
    }

    func save(_ tasks: [UploadTask], accountId: Int) {
        lock.sync {
            guard let data = try? JSONEncoder().encode(tasks) else { return }
            let url = manifestURL(accountId)
            let tmp = root.appendingPathComponent("tasks-\(accountId).json.tmp")
            do {
                try data.write(to: tmp, options: .atomic)
                if fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: tmp)
                } else {
                    try fm.moveItem(at: tmp, to: url)
                }
                protect(url)
            } catch {
                // 清单写失败不该打断上传，下一次任务状态变化会再写
            }
        }
    }

    /// 锁屏后仍要能读：素材与清单都用「首次解锁后可读」，否则后台续传会 EPERM
    private func protect(_ url: URL) {
        #if os(iOS)
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                              ofItemAtPath: url.path)
        #endif
    }

    // MARK: - 素材文件

    /// 把用户选中的文件搬进队列目录（同一卷内是 rename，不复制字节），返回落盘字节数
    @discardableResult
    func adopt(source: URL, taskID: String, ext: String) throws -> Int {
        try lock.sync {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let dst = payloadURL(taskID: taskID, ext: ext)
            try? fm.removeItem(at: dst)
            do {
                try fm.moveItem(at: source, to: dst)
            } catch {
                try fm.copyItem(at: source, to: dst)
                try? fm.removeItem(at: source)
            }
            protect(dst)
            let attrs = try fm.attributesOfItem(atPath: dst.path)
            return (attrs[.size] as? NSNumber)?.intValue ?? 0
        }
    }

    func removePayload(_ task: UploadTask) {
        lock.sync {
            try? fm.removeItem(at: payloadURL(task))
        }
    }

    /// 清掉没有被任何账号任务引用的残留文件（崩溃、手动删除任务后可能留下）
    /// 其他账号的队列原片要保留，不能被当前账号的清理误删。
    func vacuum(accountId: Int, keeping tasks: [UploadTask]) {
        lock.sync {
            let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            var keep = Set(tasks.map { payloadURL($0).lastPathComponent })
            let dec = JSONDecoder()
            for name in names where name.hasPrefix("tasks-") && name.hasSuffix(".json") {
                guard let data = try? Data(contentsOf: root.appendingPathComponent(name)),
                      let other = try? dec.decode([UploadTask].self, from: data) else { continue }
                for t in other { keep.insert("\(t.id).\(t.ext)") }
            }
            for name in names {
                if name.hasPrefix("tasks-") || name.hasSuffix(".tmp") { continue }
                if keep.contains(name) { continue }
                try? fm.removeItem(at: root.appendingPathComponent(name))
            }
        }
    }

    /// 完成超过 7 天的记录从清单里隐去（网页端也是 7 天）
    func pruneFinished(_ tasks: [UploadTask], maxAge: TimeInterval = 7 * 24 * 3600) -> [UploadTask] {
        let cutoff = Date().addingTimeInterval(-maxAge)
        return tasks.filter { $0.isPending || $0.updatedAt > cutoff }
    }
}
