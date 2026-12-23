import Foundation

/// 系统相册资源 ↔ App 内素材 uuid 的映射，用来在再次导入时按「唯一编号」识别已有素材。
/// 存在 Application Support/FishspotSync/imported-assets.json，和同步快照同级。
final class AssetIdentityStore {
    static let shared = AssetIdentityStore()

    private let lock = NSLock()
    private var map: [String: String] = [:]
    private let url: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("FishspotSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("imported-assets.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            map = decoded
        }
    }

    func all() -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        return map
    }

    func register(assetId: String, mediaUuid: String) {
        guard !assetId.isEmpty, !mediaUuid.isEmpty else { return }
        lock.lock()
        let old = map[assetId]
        if old != mediaUuid {
            map[assetId] = mediaUuid
            let snapshot = map
            lock.unlock()
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        } else {
            lock.unlock()
        }
    }
}

/// 当前 App 里已经存在的素材索引：已同步到本地的、本地模式保存的、队列里还没传完的。
struct ExistingMediaIndex {
    let mediaUuids: Set<String>
    let assetMap: [String: String]
    let plainNames: Set<String>

    init(spots: [Spot], tasks: [UploadTask]) {
        var uuids = Set<String>()
        var names = Set<String>()
        for s in spots {
            for m in s.items {
                if let u = m.uuid, !u.isEmpty { uuids.insert(u) }
                if let t = m.title, !t.isEmpty { names.insert(MediaImporter.plainName(t)) }
            }
        }
        for t in tasks where t.status != .failed {
            if let u = t.mediaUuid, !u.isEmpty { uuids.insert(u) }
            let n = MediaImporter.plainName(t.displayName)
            if !n.isEmpty { names.insert(n) }
        }
        self.mediaUuids = uuids
        self.assetMap = AssetIdentityStore.shared.all()
        self.plainNames = names
    }

    func isExisting(assetId: String) -> Bool {
        guard let uuid = assetMap[assetId], !uuid.isEmpty else { return false }
        return mediaUuids.contains(uuid)
    }
}

