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
    var thumbKey: String = ""
    var viewKey: String = ""
    var posterKey: String = ""
    var playKey: String = ""
    var playStatus: String = ""
    var isDeleted: Bool = false
    var updatedTs: Int = 0
    var rev: Int = 0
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
    var status: String?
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
final class SyncService {
    static let shared = SyncService()

    private(set) var spots: [Spot] = []
    private var snapshot = SyncSnapshot()
    private var outbox: [OutboxOp] = []
    private var accountId: Int?
    private var loaded = false

    /// 服务端当前游标（网页/其他设备改过就会变）
    var cursor: Int { snapshot.cursor }
    var pendingCount: Int { outbox.filter { $0.status == .pending }.count }
    var conflictCount: Int { outbox.filter { $0.status == .conflict }.count }

    private let fm = FileManager.default
    private var root: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("FishspotSync", isDirectory: true)
    }

    private var snapshotURL: URL { root.appendingPathComponent("entities.json") }
    private var outboxURL: URL { root.appendingPathComponent("outbox.json") }
    private var metaURL: URL { root.appendingPathComponent("meta.json") }

    // MARK: - 生命周期

    /// 登录后激活：先读本地缓存（离线也能用），再后台同步
    func activate(accountId: Int?) async {
        self.accountId = accountId
        guard let acc = accountId else {
            spots = []
            snapshot = SyncSnapshot()
            outbox = []
            loaded = false
            return
        }
        if !loaded || lastAccountId != acc {
            loadFromDisk(accountId: acc)
            lastAccountId = acc
            loaded = true
        }
        spots = derive()
        await refreshRules()
        await syncNow()
    }

    private var lastAccountId: Int?

    /// 退出登录：只清内存，磁盘留着，同账号再登录还能续
    func suspend() {
        spots = []
        snapshot = SyncSnapshot()
        outbox = []
        loaded = false
        lastAccountId = nil
        accountId = nil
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
        for s in snapshot.spots where !s.isDeleted {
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
    func resolveSpot(lat: Double, lng: Double, shotAt: Date?) -> String {
        if let hit = matchSpot(lat: lat, lng: lng) { return hit.uuid }
        let alive = snapshot.spots.filter { !$0.isDeleted }.map { $0.name }
        let name = SpotRules.uniqueName(SpotRules.fallbackName(shotAt ?? Date()), existing: alive)
        return localCreateSpot(name: name, lat: lat, lng: lng)
    }

    @discardableResult
    func localCreateSpot(name: String, lat: Double, lng: Double, note: String = "") -> String {
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let spot = SyncSpot(uuid: uuid, name: name, lat: lat, lng: lng, note: note, updatedTs: nowMs())
        snapshot.spots.append(spot)
        enqueue(entity: "spot", op: "create", uuid: uuid,
                fields: ["name": name, "lat": lat, "lng": lng, "note": note])
        persist()
        spots = derive()
        return uuid
    }

    // MARK: - 本地读写（本地优先：先改本地，再入队上行）

    func localUpdateSpot(uuid: String, fields: [String: Any]) -> [Spot] {
        guard let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) else { return spots }
        if let v = fields["name"] as? String { snapshot.spots[i].name = v }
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

    func localUpdateMedia(uuid: String, fields: [String: Any]) -> [Spot] {
        guard let i = snapshot.media.firstIndex(where: { $0.uuid == uuid }) else { return spots }
        if let v = fields["title"] as? String { snapshot.media[i].title = v }
        if let v = fields["note"] as? String { snapshot.media[i].note = v }
        if let v = fields["star"] as? Bool { snapshot.media[i].star = v ? 1 : 0 }
        if let v = fields["star"] as? Int { snapshot.media[i].star = v }
        if let v = fields["species"] as? [String] { snapshot.media[i].species = v }
        if let v = fields["lat"] as? Double { snapshot.media[i].lat = v }
        if let v = fields["lng"] as? Double { snapshot.media[i].lng = v }
        snapshot.media[i].updatedTs = nowMs()
        enqueue(entity: "media", op: "update", uuid: uuid, fields: fields)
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
        guard let _ = accountId else { return }
        await pushPending()
        await pullChanges()
        pruneOutbox()
        persist()
        spots = derive()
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
            if let c = resp.cursor, c > snapshot.cursor { snapshot.cursor = c }
        } catch {
            // 网络问题：保持 pending，下次同步/回前台再试
            for i in outbox.indices where outbox[i].status == .pending {
                outbox[i].note = "网络异常，等待重试"
            }
        }
    }

    private func pullChanges() async {
        do {
            if snapshot.cursor == 0 {
                let boot: SyncBootstrapResp = try await APIClient.shared.get("/api/sync/bootstrap")
                snapshot.spots = boot.spots
                snapshot.media = boot.media
                snapshot.cursor = boot.cursor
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

    // MARK: - 应用服务端版本

    private func applyServerEntity(entity: String, data: SyncChangeData) {
        guard let uuid = data.uuid, !uuid.isEmpty else { return }
        if entity == "spot" {
            let row = SyncSpot(
                id: data.id ?? 0, uuid: uuid, name: data.name ?? "",
                lat: data.lat, lng: data.lng, place: data.place, note: data.note,
                star: data.star ?? 0, species: data.species ?? [],
                isDeleted: data.isDeleted ?? false, updatedTs: data.updatedTs ?? 0, rev: data.rev ?? 0)
            if let i = snapshot.spots.firstIndex(where: { $0.uuid == uuid }) {
                // 删除优先：服务端已删就保持删除
                snapshot.spots[i] = row.isDeleted ? row : row
            } else {
                snapshot.spots.append(row)
            }
        } else if entity == "media" {
            let row = SyncMedia(
                id: data.id ?? 0, uuid: uuid, spotUuid: data.spotUuid ?? "",
                spotId: data.spotId ?? 0, kind: data.kind ?? "photo",
                title: data.title ?? "", shotAt: data.shotAt, lat: data.lat, lng: data.lng,
                species: data.species ?? [], note: data.note, duration: data.duration,
                star: data.star ?? 0, thumbKey: data.thumbKey ?? "", viewKey: data.viewKey ?? "",
                posterKey: data.posterKey ?? "", playKey: data.playKey ?? "",
                playStatus: data.playStatus ?? "", isDeleted: data.isDeleted ?? false,
                updatedTs: data.updatedTs ?? 0, rev: data.rev ?? 0)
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
            var list = bySpot[s.uuid] ?? []
            // 与服务端一致：拍摄时间倒序、同时间按 id 倒序
            list.sort { a, b in
                let ashot = a.shotAt ?? "", bshot = b.shotAt ?? ""
                return ashot == bshot ? a.id > b.id : ashot > bshot
            }
            let items: [MediaItem] = list.map { m in
                MediaItem(
                    id: m.id, spot_id: m.spotId, kind: m.kind,
                    title: m.title.isEmpty ? nil : m.title,
                    shot_at: m.shotAt, lat: m.lat, lng: m.lng,
                    species: m.species.isEmpty ? nil : m.species.joined(separator: "、"),
                    note: m.note, duration: m.duration, star: m.star,
                    storage_key: nil, thumb_key: m.thumbKey.isEmpty ? nil : m.thumbKey,
                    poster_key: m.posterKey.isEmpty ? nil : m.posterKey,
                    view_key: m.viewKey.isEmpty ? nil : m.viewKey,
                    play_key: m.playKey.isEmpty ? nil : m.playKey,
                    uuid: m.uuid, updatedTs: m.updatedTs, is_deleted: 0)
            }
            let latest = list.compactMap { $0.shotAt }.max() ?? ""
            let first = list.first
            let coverKey = first.map { $0.thumbKey.isEmpty ? $0.posterKey : $0.thumbKey } ?? ""
            out.append(Spot(
                id: s.id, name: s.name, lat: s.lat, lng: s.lng, place: s.place, note: s.note,
                star: s.star, itemCount: items.count,
                photoCount: items.filter { !$0.isVideo }.count,
                videoCount: items.filter { $0.isVideo }.count,
                species: s.species, hasVideo: items.contains { $0.isVideo },
                starredMedia: items.filter { $0.starOn }.count,
                latest: latest,
                coverUrl: coverKey.isEmpty ? nil : "/uploads/" + coverKey,
                media: items, uuid: s.uuid, updatedTs: s.updatedTs))
        }
        out.sort { ($0.updatedTs ?? 0) > ($1.updatedTs ?? 0) }
        return out
    }

    /// 服务端刚上传完的素材：本地立刻补一条，界面不等下一次 pull
    func noteUploaded(spotUuid: String, mediaUuid: String) {
        // 简单起见交给 syncNow 拉增量，这里只触发一次同步
        Task { await syncNow() }
    }

    // MARK: - 落盘

    private func enqueue(entity: String, op: String, uuid: String, fields: [String: Any]) {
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
        guard let acc = lastAccountId ?? accountId else { return }
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        if let d = try? enc.encode(snapshot) { try? d.write(to: snapshotURL(acc), options: .atomic) }
        if let d = try? enc.encode(outbox) { try? d.write(to: outboxURL(acc), options: .atomic) }
    }

    private func loadFromDisk(accountId: Int) {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let dec = JSONDecoder()
        if let d = try? Data(contentsOf: snapshotURL(accountId)),
           let s = try? dec.decode(SyncSnapshot.self, from: d) {
            snapshot = s
        } else {
            snapshot = SyncSnapshot()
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
