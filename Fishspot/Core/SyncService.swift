import Combine
import Foundation

// MARK: - 同步实体（服务端快照的本地形态，以 uuid 为主键）

struct SyncSpot: Codable, Equatable {
    var id: Int = 0
    var uuid: String
    var name: String = ""
    var lat: Double?
    var lng: Double?
    var place: String?
    var note: String?
    var star: Int = 0
    var species: [String] = []
    var isDeleted: Bool = false
    var updatedTs: Int = 0
    var rev: Int = 0
    /// 相册类型：nil/空 = 普通钓点，"nogps" = 「无定位照片/视频」。
    /// 必须可选：老快照文件里没有这个键，非可选会让整份缓存解码失败。
    var kind: String? = nil
    /// 非会员本地创建的钓点：只保存在本机，不上云也不同步
    var local: Bool? = nil

    var isNoGps: Bool { (kind ?? "") == SpotRules.noGpsKind }
}

struct SyncMedia: Codable, Equatable {
    var id: Int = 0
    var uuid: String
    var spotUuid: String = ""
    var spotId: Int = 0
    var kind: String = "photo"
    var title: String = ""
    var shotAt: String?
    var lat: Double?
    var lng: Double?
    var species: [String] = []
    var note: String?
    var duration: String?
    var star: Int = 0
    /// 原始文件（视频转码前就靠它播：AVPlayer 直接放 .mov/.mp4 没问题）
    var storageKey: String = ""
    var thumbKey: String = ""
    var viewKey: String = ""
    var posterKey: String = ""
    var playKey: String = ""
    var playStatus: String = ""
    var isDeleted: Bool = false
    var updatedTs: Int = 0
    var rev: Int = 0
    /// 手动调整的显示方向（可选保证老快照仍可解码）
    var rotation: Int? = nil
    var flip: Int? = nil
    /// 非会员本地素材：原片在本机 OriginalStore，不走上传、不参与云端删除
    var local: Bool? = nil
}

/// 本地待同步变更（outbox）。payload 存 JSON 字符串，字段按需携带。
struct OutboxOp: Codable, Equatable {
    enum Status: String, Codable {
        case pending    // 待同步
        case done       // 同步成功
        case conflict   // 同步冲突（服务端已按删除优先/最后修改胜出处理，本地以服务端版本为准）
    }

    var id: String = UUID().uuidString
    var entity: String        // spot | media
    var op: String            // create | update | delete
    var uuid: String
    var payload: String = "{}"
    var createdAt: Int = 0
    var status: Status = .pending
    var note: String = ""     // 失败原因，界面上能看到的解释
}

private struct SyncSnapshot: Codable {
    var cursor: Int = 0
    var spots: [SyncSpot] = []
    var media: [SyncMedia] = []
    /// 快照结构版本。字段有增删时递增：老快照缺新字段（例如 v1.6.1 之前的没有
    /// `storageKey`，视频因此找不到可播地址），载入时把游标归零，下次联网整份重拉。
    var schema: Int? = nil
    /// 上一次整份重拉（bootstrap）的时刻，毫秒。用于周期性全量对账：
    /// 游标可能因为老版本的缺陷被推过头（push 曾把游标顶到全局最大 seq，
    /// 跳过了并发写入的变更），只靠增量永远补不回来，得定期整份重来一遍。
    /// Optional 是为了让老快照仍能解码，否则解码失败会丢掉整个本地缓存。
    var lastFullSync: Int? = nil
    static let currentSchema = 2
}

private struct SyncBootstrapResp: Codable {
    let cursor: Int
    let serverTs: Int?
    let spots: [SyncSpot]
    let media: [SyncMedia]
}

private struct SyncChange: Codable {
    let seq: Int
    let entity: String
    let op: String
    let uuid: String
    let data: SyncChangeData?
    let serverTs: Int?
}

/// 变更里的 data 可能是 spot 快照也可能是 media 快照，用宽松解码区分
private struct SyncChangeData: Codable {
    var id: Int?
    var uuid: String?
    var spotUuid: String?
    var spotId: Int?
    var name: String?
    var kind: String?
    var title: String?
    var shotAt: String?
    var lat: Double?
    var lng: Double?
    var place: String?
    var note: String?
    var species: [String]?
    var duration: String?
    var star: Int?
    var rotation: Int?
    var flip: Int?
    var status: String?
    var storageKey: String?
    var thumbKey: String?
    var viewKey: String?
    var posterKey: String?
    var playKey: String?
    var playStatus: String?
    var isDeleted: Bool?
    var updatedTs: Int?
    var rev: Int?
}

private struct SyncPullResp: Codable {
    let cursor: Int
    let hasMore: Bool?
    let serverTs: Int?
    let changes: [SyncChange]
}

private struct SyncApplied: Codable {
    let opId: String?
    let entity: String?
    let uuid: String?
    let status: String?
    let reason: String?
    let data: SyncChangeData?
}

private struct SyncPushResp: Codable {
    let applied: [SyncApplied]
    let cursor: Int?
    let serverTs: Int?
}

/// 双向增量同步：本地优先 + outbox 上行 + 游标拉增量。
///
/// 冲突全部由服务端按「删除优先 → 最后修改胜出」裁决，客户端只做两件事：
/// 1. 上行时把服务端回的最终版本直接覆盖本地（LWW 的落地）；
/// 2. 下行时按 uuid upsert，已删除的标记删除而不是物理丢弃。
@MainActor
final class SyncService: ObservableObject {
    static let shared = SyncService()

    private(set) var spots: [Spot] = []
    /// 正在向服务端查询地名的钓点 uuid（名称右下角「查询钓点……」状态）
    @Published private(set) var namingSpotUuids: Set<String> = []
    /// 访问模式：
    /// - local：从未开通过会员，纯本地，不拉取也不推送云端
    /// - readOnly：会员已到期/不再续费，可拉取并下载已同步至云端的素材，但禁止新的云端备份与写入
    /// - cloud：有效会员，正常双向同步
    enum AccessMode { case local, readOnly, cloud }
    private(set) var accessMode: AccessMode = .local
    /// 纯本地模式（兼容旧逻辑：不拉取、不上传、本地记录标记 local）
    var localOnly: Bool { accessMode == .local }
    /// 是否可以从云端拉取/下载（有效会员或已到期会员）
    var canReadCloud: Bool { accessMode != .local }
    /// 是否允许写入云端（上传、同步上行、云端素材编辑）
    var canBackupToCloud: Bool { accessMode == .cloud }
    private var snapshot = SyncSnapshot()
    private var outbox: [OutboxOp] = []
    private var accountId: Int?
    private var loaded = false
    private var namingTasks: [String: Task<Void, Never>] = [:]
    private var activationGeneration = 0
    private var backfillRunning = false
    private var backfillLastAttempt = Date.distantPast
    private var pendingNameRetryTask: Task<Void, Never>?

    /// 服务端当前游标（网页/其他设备改过就会变）
    var cursor: Int { snapshot.cursor }
    var pendingCount: Int { outbox.filter { $0.status == .pending }.count }
    var conflictCount: Int { outbox.filter { $0.status == .conflict }.count }

    private let fm = FileManager.default
    /// 非会员本地素材的 uuid 集合（清理缓存时必须保留）
    var localMediaUuids: Set<String> {
        Set(snapshot.media.filter { !$0.isDeleted && SyncService.isLocalMedia($0) }.map { $0.uuid })
    }

    static func isLocalMedia(_ m: SyncMedia) -> Bool {
        (m.local ?? false) || m.playStatus == "local"
    }

    /// 更新会员访问模式；返回模式是否发生变化
    @discardableResult
    func setMembership(active: Bool, expired: Bool) -> Bool {
        let next: AccessMode = active ? .cloud : (expired ? .readOnly : .local)
        guard accessMode != next else { return false }
        accessMode = next
        if next != .local {
            // 开通会员/会员到期：后台同步一次（readOnly 只拉取，不上行）
            Task { [weak self] in
                guard let self else { return }
                await self.refreshRules()
                if self.canBackupToCloud {
                    await self.syncNow()
                    await self.backfillProvisionalNames(force: true)
                } else {
                    await self.pullNow()
                }
                self.onSpotsChanged?()
            }
        }
        return true
    }

    /// 兼容旧调用：仅用于纯本地/云端两态
    @discardableResult
    func setLocalOnly(_ on: Bool) -> Bool {
        setMembership(active: !on, expired: false)
    }

    private func syncProtectedMedia() {
        LocalPreview.setProtectedMedia(localMediaUuids)
    }

    private var root: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("FishspotSync", isDirectory: true)
    }

    private var snapshotURL: URL { root.appendingPathComponent("entities.json") }
    private var outboxURL: URL { root.appendingPathComponent("outbox.json") }
    private var metaURL: URL { root.appendingPathComponent("meta.json") }

    // MARK: - 生命周期

    /// 登录后激活：先把本地缓存读出来立刻返回，网络同步与地名补查放后台。
    /// 启动时绝不能在主流程里等网络，否则「呼吸 logo」会挂很久。
    func activate(accountId: Int?) async {
        activationGeneration += 1
        let gen = activationGeneration
        self.accountId = accountId
        guard let acc = accountId else {
            cancelNamingLookups()
            spots = []
            snapshot = SyncSnapshot()
            outbox = []
            loaded = false
            LocalPreview.setProtectedMedia([])
            return
        }
        AccountMediaCache.recordAccount(acc)
        if !loaded || lastAccountId != acc {
            cancelNamingLookups()
            loadFromDisk(accountId: acc)
            lastAccountId = acc
            loaded = true
        }
        if !canBackupToCloud {
            // 清掉以前导入中途崩溃/取消留下的空钓点，避免相册列表底部出现「无素材」
            pruneEmptyLocalSpots()
            scheduleLocalPosterBackfill()
        }
        spots = derive()
        syncProtectedMedia()

        if localOnly {
            // 非会员：相册只保存在本机，但钓点命名仍由服务端算法查询（后台进行）
            Task { [weak self] in
                guard let self else { return }
                await self.backfillProvisionalNames(force: true)
                guard self.activationGeneration == gen, self.accountId == acc else { return }
                self.schedulePendingNameRetryIfNeeded()
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.refreshRules()
            guard self.activationGeneration == gen, self.accountId == acc else { return }
            if self.canBackupToCloud {
                await self.syncNow()
                guard self.activationGeneration == gen, self.accountId == acc else { return }
                await self.backfillProvisionalNames(force: true)
                guard self.activationGeneration == gen, self.accountId == acc else { return }
                self.schedulePendingNameRetryIfNeeded()
            } else {
                // 会员已到期：只拉取/下载云端已有素材，不上行
                await self.pullNow()
            }
            self.onSpotsChanged?()
        }
    }

    /// 老版本的钓点名字是「2025-08-14 钓点」这类日期兜底名（那时还没有地名服务）。
    /// 启动/回前台时把仍是临时名的点改成地名：只动日期格式的名字，每轮最多 20 个；
    /// 失败不永久放弃，隔一段时间或下次回前台继续补查。
    private func backfillProvisionalNames(force: Bool = false) async {
        guard !backfillRunning else { return }
        if !force, Date().timeIntervalSince(backfillLastAttempt) < 12 { return }
        backfillRunning = true
        defer {
            backfillRunning = false
            backfillLastAttempt = Date()
        }
        var budget = 20
        var failed = 0
        var changed = false
        for s in snapshot.spots where !s.isDeleted && budget > 0 {
            guard SpotRules.isProvisionalName(s.name), let lat = s.lat, let lng = s.lng else { continue }
            guard !namingSpotUuids.contains(s.uuid) else { continue }
            budget -= 1
            namingSpotUuids.insert(s.uuid)
            let info = await PlaceResolver.fetch(lat: lat, lng: lng)
            namingSpotUuids.remove(s.uuid)
            guard let info else {
                failed += 1
                if failed >= 2 { break }
                continue
            }
            guard let i = snapshot.spots.firstIndex(where: { $0.uuid == s.uuid }),
                  !snapshot.spots[i].isDeleted,
                  SpotRules.isProvisionalName(snapshot.spots[i].name) else { continue }
            let alive = snapshot.spots
                .filter { !$0.isDeleted && $0.uuid != s.uuid }
                .map { $0.name }
            let currentPlace = snapshot.spots[i].place ?? ""
            _ = localUpdateSpot(uuid: s.uuid, fields: [
                "name": SpotRules.uniqueName(info.name, existing: alive),
                "place": currentPlace.isEmpty ? info.place : currentPlace,
            ])
            changed = true
        }
        if changed {
            await syncNow()
            onSpotsChanged?()
        }
    }

    /// 回前台 / 同步失败后由界面触发：补查仍是日期临时名的钓点（12 秒内不重复打）
    func retryProvisionalNamesIfNeeded(force: Bool = false) {
        guard loaded, accountId != nil || lastAccountId != nil else { return }
        let now = Date()
        if !force, now.timeIntervalSince(backfillLastAttempt) < 12 { return }
        let gen = activationGeneration
        let acc = accountId
        Task { [weak self] in
            guard let self else { return }
            await self.backfillProvisionalNames(force: force)
            guard self.activationGeneration == gen, self.accountId == acc else { return }
            self.schedulePendingNameRetryIfNeeded()
        }
    }

    private func schedulePendingNameRetryIfNeeded() {
        guard pendingNameRetryTask == nil else { return }
        let hasProvisional = snapshot.spots.contains { s in
            !s.isDeleted && SpotRules.isProvisionalName(s.name) && s.lat != nil && s.lng != nil
        }
        guard hasProvisional else { return }
        pendingNameRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingNameRetryTask = nil
            self.retryProvisionalNamesIfNeeded(force: true)
        }
    }

    private var lastAccountId: Int?

    /// 退出登录：只清内存，磁盘留着，同账号再登录还能续
    func suspend() {
        activationGeneration += 1
        cancelNamingLookups()
        pendingNameRetryTask?.cancel()
        pendingNameRetryTask = nil
        spots = []
        snapshot = SyncSnapshot()
        outbox = []
        loaded = false
        lastAccountId = nil
        accountId = nil
        backfillLastAttempt = .distantPast
    }

    private func cancelNamingLookups() {
        for (_, task) in namingTasks { task.cancel() }
        namingTasks.removeAll()
        namingSpotUuids.removeAll()
    }

    // MARK: - 建点（与服务端同一套规则）

    /// 归并半径，来自 `/api/sync/rules`；取不到才用默认值，绝不在两边各写死一个数字
    private(set) var mergeMeters = SpotRules.defaultMergeMeters

    func refreshRules() async {
        struct Rules: Codable { let mergeMeters: Int? }
        if let r: Rules = try? await APIClient.shared.get("/api/sync/rules"),
           let m = r.mergeMeters, m >= 10, m <= 50_000 {
            mergeMeters = m
        }
    }

    /// 半径内最近的钓点（对应服务端 `upload()` 里同一段判断）
    func matchSpot(lat: Double, lng: Double) -> SyncSpot? {
        var best: (SyncSpot, Int)?
        for s in snapshot.spots where !s.isDeleted && !s.isNoGps {
            guard let slat = s.lat, let slng = s.lng else { continue }
            let d = SpotRules.distanceMeters(lat, lng, slat, slng)
            if d <= mergeMeters, best == nil || d < best!.1 { best = (s, d) }
        }
        return best?.0
    }

    /// 上传素材前确认这个本地钓点已经在服务端。
    /// 没确认就传，服务端会按坐标另建一个点，本地平白多出一个空相册。
    func ensureSpotSynced(uuid: String) async -> Bool {
        if !hasPendingSpotCreate(uuid) { return true }
        await syncNow()
        return !hasPendingSpotCreate(uuid)
    }

    private func hasPendingSpotCreate(_ uuid: String) -> Bool {
        outbox.contains {
            $0.entity == "spot" && $0.op == "create" && $0.uuid == uuid && $0.status == .pending
        }
    }

    /// 导入素材时调用：能归入已有钓点就归入，否则在本地立刻建一个并马上上行。
    /// 建点不等上传完成，所以断网时也能「导入即见」。
    ///
    /// 命名规则：本地先按日期生成临时名，然后异步请求服务端算法检索地名并改名；
    /// 查询期间 `namingSpotUuids` 包含该钓点，界面显示「查询钓点……」。
    /// 会员与非会员走同一套流程（非会员只是不把数据同步到云端）。
    func resolveSpot(lat: Double, lng: Double, shotAt: Date?) async -> String {
        resolveSpotSync(lat: lat, lng: lng, shotAt: shotAt)
    }

    /// 同步版本：用户确认导入时调用，一次性把该建的钓点建好再入队，
    /// 中间没有挂起点，批量导入时不会为同一坐标重复建点。
    @discardableResult
    func resolveSpotSync(lat: Double, lng: Double, shotAt: Date?) -> String {
        if let hit = matchSpot(lat: lat, lng: lng) {
            // 已经存在的钓点如果还挂着日期临时名（之前查询失败/被中断），
            // 继续归入这个点并重新触发地名查询，而不是直接返回后永不改名。
            if SpotRules.isProvisionalName(hit.name),
               let hlat = hit.lat, let hlng = hit.lng {
                startSpotNameLookup(uuid: hit.uuid, lat: hlat, lng: hlng)
            }
            return hit.uuid
        }
        let uuid = createSpot(named: SpotRules.fallbackName(shotAt ?? Date()), place: "",
                              lat: lat, lng: lng)
        startSpotNameLookup(uuid: uuid, lat: lat, lng: lng)
        return uuid
    }

    /// 清理非会员本地残留的空钓点（没有任何有效素材，且不是「无定位照片/视频」）。
    /// 以前在扫描素材阶段就建点，取消导入或导入中崩溃会留下这些点。
    private func pruneEmptyLocalSpots() {
        guard !canBackupToCloud else { return }
        let used = Set(snapshot.media.filter { !$0.isDeleted }.map { $0.spotUuid })
        let before = snapshot.spots.count
        snapshot.spots.removeAll { s in
            guard !s.isDeleted, (s.local ?? false), !s.isNoGps else { return false }
            return !used.contains(s.uuid)
        }
        if snapshot.spots.count != before { persist() }
    }

    /// 补生成缺失的本地素材封面：只在本机原片还在时做，串行执行避免一次导入后集中吃内存。
    private func scheduleLocalPosterBackfill() {
        guard !canBackupToCloud else { return }
        let items = snapshot.media.filter { !$0.isDeleted && SyncService.isLocalMedia($0) }
        let missing = items.filter { m in
            LocalPreview.existingPoster(mediaUuid: m.uuid) == nil
                && OriginalStore.fileURL(cacheKey: m.uuid) != nil
        }
        guard !missing.isEmpty else { return }
        Task { [weak self] in
            var changed = false
            for m in missing {
                if Task.isCancelled { return }
                guard LocalPreview.existingPoster(mediaUuid: m.uuid) == nil,
                      let url = OriginalStore.fileURL(cacheKey: m.uuid) else { continue }
                if await LocalPreview.makePoster(mediaUuid: m.uuid,
                                                 fileURL: url,
                                                 isVideo: m.kind == "video") != nil {
                    changed = true
                }
            }
            guard changed, let self else { return }
            self.spots = self.derive()
            self.onSpotsChanged?()
        }
    }

    /// 建点：重名补序号（`XX · 2`），与服务端 `spot_name_for` 同一口径
    @discardableResult
    private func createSpot(named raw: String, place: String, lat: Double, lng: Double) -> String {
        let alive = snapshot.spots.filter { !$0.isDeleted }.map { $0.name }
        return localCreateSpot(name: SpotRules.uniqueName(raw, existing: alive),
                               lat: lat, lng: lng, place: place)
    }

    /// 拍照页等本地建点后调用：只有临时日期名才会去服务端查地名；
    /// 用户手动改过的名字不动。查询期间在钓点名称右下角显示「查询钓点……」。
    func startSpotNameLookup(uuid: String, lat: Double, lng: Double) {
        guard !namingTasks.keys.contains(uuid) else { return }
        guard let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }),
              !snapshot.spots[i].isDeleted,
              SpotRules.isProvisionalName(snapshot.spots[i].name) else { return }
        namingSpotUuids.insert(uuid)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.namingTasks.removeValue(forKey: uuid)
                self.namingSpotUuids.remove(uuid)
            }
            var info: PlaceInfo?
            for attempt in 0..<3 {
                if Task.isCancelled { return }
                if attempt > 0 {
                    let delay = UInt64(attempt) * 1_500_000_000
                    try? await Task.sleep(nanoseconds: delay)
                    if Task.isCancelled { return }
                }
                if let got = await PlaceResolver.fetch(lat: lat, lng: lng) {
                    info = got
                    break
                }
            }
            guard let info else {
                // 这一轮没查到：保留临时名，交给延时补查 / 回前台重试，不能永久放弃
                self.schedulePendingNameRetryIfNeeded()
                return
            }
            guard let i = self.snapshot.spots.firstIndex(where: { $0.uuid == uuid }),
                  !self.snapshot.spots[i].isDeleted,
                  SpotRules.isProvisionalName(self.snapshot.spots[i].name) else { return }
            let alive = self.snapshot.spots
                .filter { !$0.isDeleted && $0.uuid != uuid }
                .map { $0.name }
            let currentPlace = self.snapshot.spots[i].place ?? ""
            _ = self.localUpdateSpot(uuid: uuid, fields: [
                "name": SpotRules.uniqueName(info.name, existing: alive),
                "place": currentPlace.isEmpty ? info.place : currentPlace,
            ])
            await self.syncNow()
            self.onSpotsChanged?()
        }
        namingTasks[uuid] = task
    }

    /// 派生结果变化（本地改完、同步回来）时通知界面
    var onSpotsChanged: (() -> Void)?

    @discardableResult
    func localCreateSpot(name: String, lat: Double?, lng: Double?, place: String = "",
                         note: String = "", species: [String] = [],
                         kind: String? = nil) -> String {
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let spot = SyncSpot(uuid: uuid, name: name, lat: lat, lng: lng, place: place,
                            note: note, species: species, updatedTs: nowMs(),
                            kind: kind, local: canBackupToCloud ? nil : true)
        snapshot.spots.append(spot)
        var fields: [String: Any] = ["name": name, "place": place, "note": note]
        if let lat, let lng {
            fields["lat"] = lat
            fields["lng"] = lng
        }
        if !species.isEmpty { fields["species"] = species }
        if let kind, !kind.isEmpty { fields["kind"] = kind }
        enqueue(entity: "spot", op: "create", uuid: uuid, fields: fields)
        persist()
        spots = derive()
        return uuid
    }

    /// 「无定位照片/视频」相册：导入无坐标素材时用。
    ///
    /// 每个账号只有一个，uuid 固定（与服务端 `nogps_uuid()` 同一口径），所以
    /// 本地先建、服务端兜底建都不会变成两个同名相册。用户删过它也能恢复：
    /// 服务端对这种相册放行了「删除优先」，创建上行会把它救回来。
    func ensureNoGpsSpot() -> String {
        let uuid = SpotRules.noGpsUUID(accountId: accountId ?? lastAccountId)
        if let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) {
            guard snapshot.spots[i].isDeleted else {
                // 已经在服务端了：什么都不用做，更不能把名字推回去——
                // 用户如果把相册改过名，每次导入都被改回来会很难受
                return uuid
            }
            snapshot.spots[i].isDeleted = false
            snapshot.spots[i].updatedTs = nowMs()
            snapshot.spots[i].kind = SpotRules.noGpsKind
            if !canBackupToCloud { snapshot.spots[i].local = true }
            enqueue(entity: "spot", op: "create", uuid: uuid,
                    fields: ["name": SpotRules.noGpsName, "kind": SpotRules.noGpsKind,
                             "place": "", "note": ""])
        } else {
            snapshot.spots.append(SyncSpot(uuid: uuid, name: SpotRules.noGpsName,
                                           lat: nil, lng: nil, place: "",
                                           note: "", updatedTs: nowMs(),
                                           kind: SpotRules.noGpsKind,
                                           local: canBackupToCloud ? nil : true))
            // 不能带 lat/lng：带了就成了一个真实钓点，会跑到地图上去
            enqueue(entity: "spot", op: "create", uuid: uuid,
                    fields: ["name": SpotRules.noGpsName, "kind": SpotRules.noGpsKind,
                             "place": "", "note": ""])
        }
        persist()
        spots = derive()
        return uuid
    }

    // MARK: - 本地读写（本地优先：先改本地，再入队上行）

    func localUpdateSpot(uuid: String, fields: [String: Any]) -> [Spot] {
        guard let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) else { return spots }
        if let v = fields["name"] as? String { snapshot.spots[i].name = v }
        if let v = fields["place"] as? String { snapshot.spots[i].place = v }
        if let v = fields["note"] as? String { snapshot.spots[i].note = v }
        if let v = fields["star"] as? Bool { snapshot.spots[i].star = v ? 1 : 0 }
        if let v = fields["star"] as? Int { snapshot.spots[i].star = v }
        if let v = fields["species"] as? [String] { snapshot.spots[i].species = v }
        snapshot.spots[i].updatedTs = nowMs()
        enqueue(entity: "spot", op: "update", uuid: uuid, fields: fields)
        persist()
        spots = derive()
        return spots
    }

    func localDeleteSpot(uuid: String) -> [Spot] {
        guard let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) else { return spots }
        snapshot.spots[i].isDeleted = true
        snapshot.spots[i].updatedTs = nowMs()
        for j in snapshot.media.indices where snapshot.media[j].spotUuid == uuid {
            snapshot.media[j].isDeleted = true
        }
        enqueue(entity: "spot", op: "delete", uuid: uuid, fields: [:])
        persist()
        spots = derive()
        return spots
    }

    /// 这条素材是否已经落到本地快照（服务端已有记录）。
    /// 队列里、只存在于本机的素材不在快照里，任何「改素材」的操作都应当先问这一句。
    func hasMedia(uuid: String) -> Bool {
        snapshot.media.contains { $0.uuid == uuid && !$0.isDeleted }
    }

    /// 这条素材是否本地素材（非云端备份数据）
    func isLocalMedia(uuid: String) -> Bool {
        guard let m = snapshot.media.first(where: { $0.uuid == uuid && !$0.isDeleted }) else { return false }
        return SyncService.isLocalMedia(m)
    }

    /// 这个钓点是否本地钓点（未同步到云端）
    func isLocalSpot(uuid: String) -> Bool {
        guard let s = snapshot.spots.first(where: { $0.uuid == uuid && !$0.isDeleted }) else { return false }
        return s.local ?? false
    }

    func localUpdateMedia(uuid: String, fields: [String: Any]) -> [Spot] {
        guard let i = snapshot.media.firstIndex(where: { $0.uuid == uuid }) else { return spots }
        if let v = fields["title"] as? String { snapshot.media[i].title = v }
        if let v = fields["note"] as? String { snapshot.media[i].note = v }
        if let v = fields["star"] as? Bool { snapshot.media[i].star = v ? 1 : 0 }
        if let v = fields["star"] as? Int { snapshot.media[i].star = v }
        if let v = fields["species"] as? [String] { snapshot.media[i].species = v }
        if let v = fields["lat"] as? Double { snapshot.media[i].lat = v }
        if let v = fields["lng"] as? Double { snapshot.media[i].lng = v }
        if let v = fields["rotation"] as? Int { snapshot.media[i].rotation = MediaTransform.normalize(v) }
        if let v = fields["flip"] as? Int { snapshot.media[i].flip = v != 0 ? 1 : 0 }
        snapshot.media[i].updatedTs = nowMs()
        let isLocalMedia = (snapshot.media[i].local ?? false) || snapshot.media[i].playStatus == "local"
        enqueue(entity: "media", op: "update", uuid: uuid, fields: fields)
        // 本地素材不走服务端；改坐标后同步更新所在钓点的位置，
        // 单素材时落到新针位置，多素材时取平均，避免钓点标记留在旧位置
        if isLocalMedia, let si = snapshot.spots.firstIndex(where: { $0.uuid == snapshot.media[i].spotUuid }) {
            let peers = snapshot.media.filter {
                $0.spotUuid == snapshot.spots[si].uuid && !$0.isDeleted && $0.lat != nil && $0.lng != nil
            }
            if let lat = snapshot.media[i].lat, let lng = snapshot.media[i].lng {
                if peers.count <= 1 {
                    snapshot.spots[si].lat = lat
                    snapshot.spots[si].lng = lng
                } else {
                    let sumLat = peers.reduce(0.0) { $0 + ($1.lat ?? 0) }
                    let sumLng = peers.reduce(0.0) { $0 + ($1.lng ?? 0) }
                    snapshot.spots[si].lat = sumLat / Double(peers.count)
                    snapshot.spots[si].lng = sumLng / Double(peers.count)
                }
                snapshot.spots[si].updatedTs = nowMs()
            }
        }
        persist()
        spots = derive()
        return spots
    }

    /// 非会员本地素材入库：直接写进本地快照（playStatus=local），
    /// derive 后与云端素材一样走 MediaItem 渲染、编辑、删除。
    @discardableResult
    func addLocalMedia(spotUuid: String, mediaUuid: String, kind: String, title: String,
                       shotAt: Date?, lat: Double?, lng: Double?,
                       species: [String] = [], note: String? = nil,
                       duration: String? = nil, star: Int = 0,
                       shotText: String? = nil) -> [Spot] {
        guard !spotUuid.isEmpty, !mediaUuid.isEmpty else { return spots }
        let given = shotText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stamp = given.isEmpty ? shotAt.map { SyncService.stampText($0) } : given
        let plain = SyncService.plainTitle(title, fallback: stamp ?? SyncService.stampText(Date()))
        if let i = snapshot.media.firstIndex(where: { $0.uuid == mediaUuid }) {
            snapshot.media[i].isDeleted = false
            snapshot.media[i].spotUuid = spotUuid
            snapshot.media[i].kind = kind
            snapshot.media[i].title = plain
            snapshot.media[i].shotAt = stamp
            snapshot.media[i].lat = lat
            snapshot.media[i].lng = lng
            snapshot.media[i].species = species
            snapshot.media[i].note = note
            snapshot.media[i].duration = duration
            snapshot.media[i].star = star
            snapshot.media[i].updatedTs = nowMs()
            snapshot.media[i].playStatus = "local"
            snapshot.media[i].local = true
        } else {
            snapshot.media.append(SyncMedia(
                uuid: mediaUuid, spotUuid: spotUuid, kind: kind, title: plain,
                shotAt: stamp, lat: lat, lng: lng, species: species, note: note,
                duration: duration, star: star, playStatus: "local",
                updatedTs: nowMs(), local: true))
        }
        if let si = snapshot.spots.firstIndex(where: { $0.uuid == spotUuid }) {
            snapshot.spots[si].updatedTs = nowMs()
        }
        persist()
        spots = derive()
        return spots
    }

    func localDeleteMedia(uuid: String) -> [Spot] {
        guard let i = snapshot.media.firstIndex(where: { $0.uuid == uuid }) else { return spots }
        let spotUuid = snapshot.media[i].spotUuid
        snapshot.media[i].isDeleted = true
        snapshot.media[i].updatedTs = nowMs()
        enqueue(entity: "media", op: "delete", uuid: uuid, fields: [:])
        // 钓点里最后一条素材被删 → 钓点也随之删除（与服务端 recount_spot 的规则一致）
        let alive = snapshot.media.contains { $0.spotUuid == spotUuid && !$0.isDeleted }
        if !alive, let si = snapshot.spots.firstIndex(where: { $0.uuid == spotUuid }) {
            snapshot.spots[si].isDeleted = true
            enqueue(entity: "spot", op: "delete", uuid: spotUuid, fields: [:])
        }
        persist()
        spots = derive()
        return spots
    }

    // MARK: - 同步

    func syncNow() async {
        guard let _ = accountId, !localOnly else { return }
        if canBackupToCloud { await pushPending() }
        await pullChanges()
        pruneOutbox()
        persist()
        spots = derive()
    }

    /// 只拉取云端的只读同步（会员到期后仍可查看/下载已同步素材）
    func pullNow() async {
        guard let _ = accountId, canReadCloud else { return }
        await pullChanges()
        persist()
        spots = derive()
        syncProtectedMedia()
    }

    private func pushPending() async {
        let batch = Array(outbox.filter { $0.status == .pending }.prefix(50))
        guard !batch.isEmpty else { return }
        let ops: [[String: Any]] = batch.map { op in
            ["opId": op.id, "entity": op.entity, "op": op.op, "uuid": op.uuid,
             "data": (try? JSONSerialization.jsonObject(with: Data(op.payload.utf8))) ?? [:],
             "clientTs": op.createdAt]
        }
        do {
            let resp: SyncPushResp = try await APIClient.shared.post(
                "/api/sync/push", json: ["clientId": clientId(), "ops": ops])
            for (idx, r) in resp.applied.enumerated() {
                guard idx < batch.count else { break }
                let localId = batch[idx].id
                guard let oi = outbox.firstIndex(where: { $0.id == localId }) else { continue }
                switch r.status ?? "ok" {
                case "ok":
                    outbox[oi].status = .done
                    if let d = r.data { applyServerEntity(entity: r.entity ?? batch[idx].entity, data: d) }
                case "deleted":
                    // 规则 1：服务端已删除，本地也保持删除
                    outbox[oi].status = .done
                    outbox[oi].note = "对象已删除，删除状态优先"
                    if let d = r.data { applyServerEntity(entity: r.entity ?? batch[idx].entity, data: d) }
                    markLocalDeleted(entity: r.entity ?? batch[idx].entity, uuid: r.uuid ?? batch[idx].uuid)
                default:
                    outbox[oi].status = .conflict
                    outbox[oi].note = r.reason ?? "服务端拒绝该变更"
                }
            }
            // 这里以前会把服务端回的 cursor 顶到本地游标上，而那个值是「处理完之后的
            // 全局最大 seq」：push 期间上传线程新建的钓点、另一台设备刚写的内容，
            // seq 都更小，于是被当成已读永久跳过（v1.8.0 及以前丢数据的原因）。
            // 游标只能由 pull 的增量流推进，上行一律不碰。
        } catch {
            // 网络问题：保持 pending，下次同步/回前台再试
            for i in outbox.indices where outbox[i].status == .pending {
                outbox[i].note = "网络异常，等待重试"
            }
        }
    }

    private func pullChanges() async {
        if needsFullResync() {
            // 整份重拉：老版本可能已经把游标推过头，被跳过的变更靠增量永远补不回来
            snapshot.cursor = 0
        }
        do {
            if snapshot.cursor == 0 {
                // 非会员本地数据（本地钓点/素材）不能被整份对账冲掉：先记下来，覆盖后再拼回去
                let keepSpots = snapshot.spots.filter { !$0.isDeleted && ($0.local ?? false) }
                let keepMedia = snapshot.media.filter { !$0.isDeleted && SyncService.isLocalMedia($0) }
                let boot: SyncBootstrapResp = try await APIClient.shared.get("/api/sync/bootstrap")
                snapshot.spots = boot.spots
                snapshot.media = boot.media
                for s in keepSpots where !snapshot.spots.contains(where: { $0.uuid == s.uuid }) {
                    snapshot.spots.append(s)
                }
                for m in keepMedia where !snapshot.media.contains(where: { $0.uuid == m.uuid }) {
                    snapshot.media.append(m)
                }
                snapshot.cursor = boot.cursor
                snapshot.lastFullSync = nowMs()
            } else {
                var cursor = snapshot.cursor
                for _ in 0..<10 {
                    let page: SyncPullResp = try await APIClient.shared.get(
                        "/api/sync/pull", query: [URLQueryItem(name: "cursor", value: "\(cursor)")])
                    for ch in page.changes {
                        if let d = ch.data {
                            applyServerEntity(entity: ch.entity, data: d)
                        } else if ch.op == "delete" {
                            markLocalDeleted(entity: ch.entity, uuid: ch.uuid)
                        }
                    }
                    cursor = page.cursor
                    if !(page.hasMore ?? false) { break }
                }
                snapshot.cursor = cursor
            }
        } catch {
            // 离线：继续用本地缓存，等下一次触发
        }
    }

    /// 是否该做一次整份对账。
    ///
    /// 游标是单调的，只要有一次被推过头（老版本 push 会把游标顶到全局最大 seq），
    /// 被跳过的那几条就再也不会出现在增量里。所以除了修掉推游标的地方，
    /// 还要给已经漂移的设备一条自愈路径：一天一次整份重拉。
    ///
    /// 只挡「待推送」的改动：bootstrap 会整份覆盖快照，会把还没上行的字段冲掉。
    /// conflict 状态的 op 不用挡——那是服务端已经裁决过的，本地本来就要以服务端为准；
    /// 而且冲突记录会保留一段时间，拿它挡会让对账永远跑不起来。
    private func needsFullResync() -> Bool {
        if outbox.contains(where: { $0.status == .pending }) { return false }
        guard let last = snapshot.lastFullSync else { return true }
        return nowMs() - last > 24 * 3600 * 1000
    }

    // MARK: - 应用服务端版本

    private func applyServerEntity(entity: String, data: SyncChangeData) {
        guard let uuid = data.uuid, !uuid.isEmpty else { return }
        if entity == "spot" {
            // 老服务端/部分更新的回包可能不带 kind：沿用本地已知的类型，
            // 否则「无定位照片/视频」会突然变成普通钓点跑到地图上
            let priorKind = snapshot.spots.first(where: { $0.uuid == uuid })?.kind
            let row = SyncSpot(
                id: data.id ?? 0, uuid: uuid, name: data.name ?? "",
                lat: data.lat, lng: data.lng, place: data.place, note: data.note,
                star: data.star ?? 0, species: data.species ?? [],
                isDeleted: data.isDeleted ?? false, updatedTs: data.updatedTs ?? 0, rev: data.rev ?? 0,
                kind: data.kind ?? priorKind)
            if let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) {
                snapshot.spots[i] = row
            } else {
                snapshot.spots.append(row)
            }
        } else if entity == "media" {
            let row = SyncMedia(
                id: data.id ?? 0, uuid: uuid, spotUuid: data.spotUuid ?? "",
                spotId: data.spotId ?? 0, kind: data.kind ?? "photo",
                title: data.title ?? "", shotAt: data.shotAt, lat: data.lat, lng: data.lng,
                species: data.species ?? [], note: data.note, duration: data.duration,
                star: data.star ?? 0, storageKey: data.storageKey ?? "",
                thumbKey: data.thumbKey ?? "", viewKey: data.viewKey ?? "",
                posterKey: data.posterKey ?? "", playKey: data.playKey ?? "",
                playStatus: data.playStatus ?? "", isDeleted: data.isDeleted ?? false,
                updatedTs: data.updatedTs ?? 0, rev: data.rev ?? 0,
                rotation: data.rotation ?? 0, flip: data.flip ?? 0)
            if let i = snapshot.media.firstIndex(where: { $0.uuid == uuid }) {
                snapshot.media[i] = row
            } else {
                snapshot.media.append(row)
            }
        }
    }

    private func markLocalDeleted(entity: String, uuid: String) {
        if entity == "spot", let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) {
            snapshot.spots[i].isDeleted = true
            for j in snapshot.media.indices where snapshot.media[j].spotUuid == uuid {
                snapshot.media[j].isDeleted = true
            }
        } else if entity == "media", let i = snapshot.media.firstIndex(where: { $0.uuid == uuid }) {
            snapshot.media[i].isDeleted = true
        }
    }

    // MARK: - 派生 UI 模型

    private func derive() -> [Spot] {
        var bySpot: [String: [SyncMedia]] = [:]
        for m in snapshot.media where !m.isDeleted {
            bySpot[m.spotUuid, default: []].append(m)
        }
        let aliveSpots = snapshot.spots.filter { !$0.isDeleted }
        var out: [Spot] = []
        for s in aliveSpots {
            let serverMedia = bySpot[s.uuid] ?? []
            let known = Set(serverMedia.map { $0.uuid })

            // 一条素材的排序权重：拍摄时间倒序，同一时间按「新的在前」
            var rows: [(item: MediaItem, shotAt: String, weight: Int)] = []
            for m in serverMedia {
                let isLocal = SyncService.isLocalMedia(m)
                let note = isLocal ? nil : UploadManager.shared.localNote(forMedia: m.uuid)
                // 封面优先用本机那份（刚由这台手机上传的素材）：不闪、也不用等网络
                let poster = LocalPreview.existingPoster(mediaUuid: m.uuid)
                let localPath: String?
                if isLocal {
                    localPath = OriginalStore.fileURL(cacheKey: m.uuid)?.path
                } else {
                    localPath = UploadManager.shared.localFileURL(forMedia: m.uuid)?.path
                }
                // 本地照片封面还没生成好时直接用原图顶一下，避免卡片出现「无素材」
                let localPoster: String? = poster ?? ((isLocal && m.kind != "video") ? localPath : nil)
                let item = MediaItem(
                    id: m.id, spot_id: m.spotId, kind: m.kind,
                    title: m.title.isEmpty ? nil : m.title,
                    shot_at: m.shotAt, lat: m.lat, lng: m.lng,
                    species: m.species.isEmpty ? nil : SpeciesRules.line(m.species),
                    note: m.note, duration: m.duration, star: m.star,
                    storage_key: m.storageKey.isEmpty ? nil : m.storageKey,
                    thumb_key: m.thumbKey.isEmpty ? nil : m.thumbKey,
                    poster_key: m.posterKey.isEmpty ? nil : m.posterKey,
                    view_key: m.viewKey.isEmpty ? nil : m.viewKey,
                    play_key: m.playKey.isEmpty ? nil : m.playKey,
                    uuid: m.uuid, updatedTs: m.updatedTs, is_deleted: 0,
                    localPath: localPath,
                    localPoster: localPoster,
                    localNote: note?.text, localProgress: note?.progress,
                    rotation: m.rotation ?? 0, flip: m.flip ?? 0)
                rows.append((item, m.shotAt ?? "", m.id))
            }

            // 还只在手机队列里、服务端没有的素材：也要立刻出现在相册里，
            // 这样「导入完点进详情就能看/播」，而不是等上传完才蹦出来。
            for local in UploadManager.shared.localMedia(forSpot: s.uuid) where !known.contains(local.uuid) {
                let shotText = SyncService.stampText(local.shotAt ?? local.createdAt)
                let note = UploadManager.shared.localNote(forMedia: local.uuid, includeFinished: true)
                let item = MediaItem(
                    id: 0, spot_id: s.id, kind: local.isVideo ? "video" : "photo",
                    title: SyncService.plainTitle(local.title, fallback: shotText),
                    shot_at: shotText, lat: s.lat, lng: s.lng,
                    species: nil, note: nil, duration: nil, star: 0,
                    storage_key: nil, thumb_key: nil, poster_key: nil,
                    view_key: nil, play_key: nil,
                    uuid: local.uuid, updatedTs: 0, is_deleted: 0,
                    localPath: local.fileURL?.path, localPoster: local.posterPath,
                    localNote: note?.text ?? "待上传",
                    localProgress: note?.progress,
                    rotation: local.rotation ?? 0, flip: local.flip ?? 0)
                // 同拍摄时间时本地这条排前面（weight 用时间戳，一定大于库里的自增 id）
                rows.append((item, shotText, Int(local.createdAt.timeIntervalSince1970)))
            }

            rows.sort { a, b in
                a.shotAt == b.shotAt ? a.weight > b.weight : a.shotAt > b.shotAt
            }
            let items = rows.map { $0.item }
            // 没有任何素材的空钓点不要出现在相册列表里（否则卡片只能显示「无素材」）
            guard !items.isEmpty else { continue }
            let latest = rows.compactMap { $0.shotAt.isEmpty ? nil : $0.shotAt }.max() ?? ""
            let coverKey = items.first?.thumbPath ?? ""
            out.append(Spot(
                id: s.id, name: s.name, lat: s.lat, lng: s.lng, place: s.place, note: s.note,
                star: s.star, itemCount: items.count,
                photoCount: items.filter { !$0.isVideo }.count,
                videoCount: items.filter { $0.isVideo }.count,
                species: s.species, hasVideo: items.contains { $0.isVideo },
                starredMedia: items.filter { $0.starOn }.count,
                latest: latest,
                coverUrl: coverKey.isEmpty ? nil : "/uploads/" + coverKey,
                media: items, uuid: s.uuid, updatedTs: s.updatedTs, kind: s.kind))
        }
        out.sort { ($0.updatedTs ?? 0) > ($1.updatedTs ?? 0) }
        return out
    }

    /// 与服务端 `shot_at` 同格式（本地时间 `yyyy-MM-dd HH:mm:ss`），
    /// 否则「本地这条」和「服务端那条」排序会错位。
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func stampText(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    /// 队列里存的是相册原始文件名（`IMG_4521.MOV`），服务端落库时会剥掉扩展名。
    /// 本地这条先按同样的口径显示，上传完成、服务端版本回来后标题不会跳一下。
    static func plainTitle(_ name: String, fallback: String) -> String {
        let raw = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return fallback }
        guard let dot = raw.lastIndex(of: ".") else { return raw }
        let ext = raw[raw.index(after: dot)...]
        // 只剥真正的扩展名：2–5 个字母（`MOV` / `jpeg` / `HEIC`），
        // 不碰 `2026.12.07` 这种名字里的日期点
        guard (2...5).contains(ext.count), ext.allSatisfy({ $0.isLetter }) else { return raw }
        let stem = String(raw[..<dot])
        return stem.isEmpty ? raw : stem
    }

    /// 本地队列的素材有变化（入队 / 封面生成好 / 上传完成）时重算派生结果
    func refreshLocalMedia() {
        spots = derive()
    }

    /// 服务端刚上传完的素材：本地立刻补一条，界面不等下一次 pull
    func noteUploaded(spotUuid: String, mediaUuid: String) {
        // 简单起见交给 syncNow 拉增量，这里只触发一次同步
        Task { await syncNow() }
    }

    // MARK: - 落盘

    private func enqueue(entity: String, op: String, uuid: String, fields: [String: Any]) {
        // 非会员/会员到期只读：所有改动只落本机，不产生云端待同步操作
        guard canBackupToCloud else { return }
        let data = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data("{}".utf8)
        outbox.append(OutboxOp(entity: entity, op: op, uuid: uuid,
                               payload: String(data: data, encoding: .utf8) ?? "{}",
                               createdAt: nowMs(), status: .pending))
    }

    private func pruneOutbox() {
        // 成功的立即移除，冲突保留最近 20 条用于提示
        outbox.removeAll { $0.status == .done }
        let conflicts = outbox.filter { $0.status == .conflict }
        if conflicts.count > 20 {
            let keep = Set(conflicts.suffix(20).map { $0.id })
            outbox.removeAll { $0.status == .conflict && !keep.contains($0.id) }
        }
    }

    private func persist() {
        syncProtectedMedia()
        guard let acc = lastAccountId ?? accountId else { return }
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        // 落盘的快照永远带当前结构版本，下次载入就知道要不要重拉
        snapshot.schema = SyncSnapshot.currentSchema
        if let d = try? enc.encode(snapshot) { try? d.write(to: snapshotURL(acc), options: .atomic) }
        if let d = try? enc.encode(outbox) { try? d.write(to: outboxURL(acc), options: .atomic) }
    }

    private func loadFromDisk(accountId: Int) {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let dec = JSONDecoder()
        if let d = try? Data(contentsOf: snapshotURL(accountId)),
           let s = try? dec.decode(SyncSnapshot.self, from: d) {
            snapshot = s
            if (s.schema ?? 0) < SyncSnapshot.currentSchema {
                // 旧结构的快照先照常显示（离线也有内容），但把游标归零：
                // 下一次联网走 bootstrap 整份重拉，缺的字段就补齐了
                snapshot.cursor = 0
                snapshot.schema = SyncSnapshot.currentSchema
            }
        } else {
            snapshot = SyncSnapshot()
            snapshot.schema = SyncSnapshot.currentSchema
        }
        if let d = try? Data(contentsOf: outboxURL(accountId)),
           let o = try? dec.decode([OutboxOp].self, from: d) {
            outbox = o.filter { $0.status != .done }
        } else {
            outbox = []
        }
    }

    private func snapshotURL(_ acc: Int) -> URL { root.appendingPathComponent("entities-\(acc).json") }
    private func outboxURL(_ acc: Int) -> URL { root.appendingPathComponent("outbox-\(acc).json") }

    private func clientId() -> String {
        let key = "fs_sync_client_id"
        if let v = UserDefaults.standard.string(forKey: key) { return v }
        let v = UUID().uuidString
        UserDefaults.standard.set(v, forKey: key)
        return v
    }

    private func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
}
