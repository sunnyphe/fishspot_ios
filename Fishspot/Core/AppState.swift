import Combine
import Foundation
import SwiftUI
import UIKit

enum MapMode: String {
    case standard
    case satellite
}

enum MainTab: String, CaseIterable {
    case album = "相册"
    case map = "地图"
    case mine = "我的"
}

/// 相册展示方式：网格 / 图文列表 / 列表（纯文本，无封面）
enum AlbumLayout: String, CaseIterable, Identifiable {
    case grid, list, text

    var id: String { rawValue }

    var label: String {
        switch self {
        case .grid: return "网格"
        case .list: return "图文列表"
        case .text: return "列表"
        }
    }

    var icon: String {
        switch self {
        case .grid: return "square.grid.2x2"
        case .list: return "rectangle.grid.1x2"
        case .text: return "list.bullet"
        }
    }

    /// 列表形态（支持左右滑的两种）
    var isRow: Bool { self != .grid }
}

struct SimpleOK: Codable {
    let ok: Bool?
}

/// 服务端 `/api/app/version` 返回的版本更新信息
struct AppUpdateInfo: Decodable, Equatable {
    let ok: Bool?
    let version: String
    let forceUpdate: Bool?
    let notes: String?
    let storeUrl: String?
    let serverTs: Int?

    var isForced: Bool { forceUpdate ?? false }
    var storeLink: URL? {
        let raw = (storeUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: raw), !raw.isEmpty { return u }
        return URL(string: "https://apps.apple.com/app/id6847605708")
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var account: Account?
    @Published var mustChangePwd = false
    @Published var spots: [Spot] = []
    @Published var facets: [SpeciesFacet] = []
    @Published var query: String = ""
    @Published var filter: String = "全部"
    /// 相册展示方式：网格 / 图文列表 / 列表。旧版本只存了布尔 `fs_albumList`，这里做一次迁移
    @Published var albumLayout: AlbumLayout = {
        if let raw = UserDefaults.standard.string(forKey: "fs_albumLayout"),
           let v = AlbumLayout(rawValue: raw) { return v }
        return UserDefaults.standard.bool(forKey: "fs_albumList") ? .list : .grid
    }()
    /// 排序：与网页 `?sort=` 三档一致，本地生效（列表已全量加载，切排序不必再打接口）
    @Published var sort: SpotSort = SpotSort(rawValue: UserDefaults.standard.string(forKey: "fs_sort") ?? "") ?? .latest
    /// 鱼种候选：服务端历史 + 本机添加记录合并排序后的「常见鱼种」。
    /// 用户添加过的鱼种（含手动输入的自定义鱼种）排前面，次数越多越靠前。
    @Published var speciesCandidates: [SpeciesItem] = []
    /// 服务端返回的原始候选（本机新增/排序时作为基线，避免每次都要重新请求）
    private var serverSpeciesCandidates: [SpeciesItem] = []
    /// 刚导入新建的钓点（Spot.key）：临时置顶并打「新建」角标，5 分钟后自动失效
    @Published var freshSpotKeys: [String] = []
    /// 刚导入「追加了素材」的已有相册：只临时置顶，不打「新建」角标（它不是新建的）
    @Published var bumpedSpotKeys: [String] = []
    private var freshStamp = Date.distantPast
    private var bumpStamp = Date.distantPast

    @Published var tab: MainTab = .album
    @Published var isBooting = true
    @Published var loading = false
    @Published var toast: String?
    @Published var openedSpot: Spot?
    /// 从详情页「在地图中查看」跳过来时要选中的钓点。用 key（uuid）而不是 id：
    /// 本地新建的钓点 id 都是 0，拿 id 会跳到另一个新钓点上去。
    @Published var focusSpotKey: String?
    @Published var showUpload = false
    @Published var showCamera = false
    @Published var showMembership = false
    /// 地图模式：标准 / 卫星
    @Published var mapMode: MapMode = {
        if let raw = UserDefaults.standard.string(forKey: "fs_mapMode"),
           let mode = MapMode(rawValue: raw) { return mode }
        return UserDefaults.standard.bool(forKey: "fs_mapSatellite") ? .satellite : .standard
    }()
    @Published var justLoggedIn = false
    /// 版本更新检查结果与可选更新弹窗状态
    @Published var updateInfo: AppUpdateInfo?
    @Published var showOptionalUpdate = false
    /// 正在向服务端查询地名的钓点 uuid（钓点名称右下角显示「查询钓点……」）
    @Published var namingSpotUuids: Set<String> = []
    /// 是否已开启「面容登录」。开启时把当前 token 另存一份到 Keychain，
    /// 退出登录后仍可用面容 ID 重新进入同一个账号。
    @Published var faceIDEnabled: Bool = UserDefaults.standard.bool(forKey: "fs_faceIDEnabled")

    private(set) var token: String?
    private var cancellables = Set<AnyCancellable>()
    /// 深链 `fishspot://share/<token>` 带来的待导入分享（未登录/启动中先暂存）
    private var pendingShare: (token: String, action: String?)?
    private var shareImporting = false

    init() {
        // 会员状态决定访问模式：有效会员双向同步；到期会员只读云端；从未开通纯本地。
        SyncService.shared.setMembership(active: MembershipStore.shared.isMember,
                                         expired: MembershipStore.shared.isExpiredMember)
        MembershipStore.shared.onServerAccountUpdated = { [weak self] acc in
            Task { @MainActor in
                guard let self else { return }
                self.account = acc
                APIClient.shared.mediaToken = acc.mediaToken
            }
        }
        MembershipStore.shared.$isMember
            .combineLatest(MembershipStore.shared.$isExpiredMember)
            .receive(on: RunLoop.main)
            .sink { [weak self] member, expired in
                self?.applyMembership(member, expired: expired)
            }
            .store(in: &cancellables)
        SyncService.shared.$namingSpotUuids
            .receive(on: RunLoop.main)
            .sink { [weak self] ids in
                self?.namingSpotUuids = ids
            }
            .store(in: &cancellables)
        // 上传队列是单例，跑完一批（含被系统掐断后续传完成）时刷新相册
        UploadManager.shared.onBatchDone = { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                await self.loadSpots()
                self.showToast("上传完成 \(ok) 项")
            }
        }
        // 本机队列一有变化（入队 / 封面图生成好 / 上传完成）就重算派生结果：
        // 相册和详情页要立刻显示刚导入的素材，不能等服务端同步
        UploadManager.shared.onLocalChange = { [weak self] in
            Task { @MainActor in self?.refreshLocalMedia() }
        }
        SyncService.shared.onSpotsChanged = { [weak self] in
            Task { @MainActor in self?.applySyncResult() }
        }
    }

    var isMember: Bool { MembershipStore.shared.isMember }
    var isExpiredMember: Bool { MembershipStore.shared.isExpiredMember }
    /// 是否可以编辑该钓点（会员到期后云端素材只读，本地素材照常可编辑）
    func canEdit(_ spot: Spot) -> Bool {
        if SyncService.shared.canBackupToCloud || SyncService.shared.localOnly { return true }
        guard let uuid = spot.uuid, !uuid.isEmpty else { return true }
        return SyncService.shared.isLocalSpot(uuid: uuid)
    }
    func canEdit(_ media: MediaItem) -> Bool {
        if SyncService.shared.canBackupToCloud || SyncService.shared.localOnly { return true }
        guard let uuid = media.uuid, !uuid.isEmpty else { return true }
        if !SyncService.shared.hasMedia(uuid: uuid) { return true }
        return SyncService.shared.isLocalMedia(uuid: uuid)
    }

    /// 这个钓点是否正在等待服务端返回地名
    func isNamingSpot(_ spot: Spot) -> Bool {
        guard let u = spot.uuid, !u.isEmpty else { return false }
        return namingSpotUuids.contains(u)
    }

    private func applyMembership(_ member: Bool, expired: Bool) {
        let changed = SyncService.shared.setMembership(active: member, expired: expired)
        if !member {
            if expired { UploadManager.shared.pauseForNoCloudBackup() }
            return
        }
        guard changed, account != nil else { return }
        // 刚开通/续费会员：恢复云端队列并同步一次
        UploadManager.shared.retryAll()
        Task { [weak self] in
            await SyncService.shared.syncNow()
            self?.applySyncResult()
        }
    }

    func setMapMode(_ mode: MapMode) {
        guard mapMode != mode else { return }
        mapMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "fs_mapMode")
        UserDefaults.standard.set(mode == .satellite, forKey: "fs_mapSatellite")
    }

    /// 本地队列变化后刷新界面（不联网）
    func refreshLocalMedia() {
        SyncService.shared.refreshLocalMedia()
        applySyncResult()
    }

    // MARK: - 版本更新检查

    /// 启动时静默检查；当前已是最新或无网络则无感。
    func checkAppVersion() async {
        do {
            let info: AppUpdateInfo = try await APIClient.shared.get("/api/app/version",
                                                                     attempts: 1, timeout: 8)
            let latest = info.version.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !latest.isEmpty else { return }
            let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            guard Self.compareVersion(latest, current) > 0 else { return }
            DebugLog.info("发现新版本 \(latest) 当前 \(current) force=\(info.isForced)")
            updateInfo = info
            showOptionalUpdate = !info.isForced
        } catch {
            DebugLog.info("版本检查失败（静默忽略）：\(error.localizedDescription)")
        }
    }

    /// 语义化版本比较：a > b 返回 1，相等 0，小于 -1
    nonisolated static func compareVersion(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    func openAppStore() {
        if let url = updateInfo?.storeLink {
            UIApplication.shared.open(url)
        }
    }

    /// 进入会员中心时向服务端刷新一次账号会员方案（后台可能刚调整过月度/年度）
    func refreshMembership() async {
        guard let saved = token, !saved.isEmpty else { return }
        APIClient.shared.token = saved
        do {
            let me: Account = try await APIClient.shared.get("/api/me", attempts: 1, timeout: 8)
            account = me
            APIClient.shared.mediaToken = me.mediaToken
            MembershipStore.shared.accountId = me.id
            MembershipStore.shared.setServerMember(me.isMemberAccount, plan: me.serverMemberPlan,
                                                   expired: me.serverMemberExpired,
                                                   expiresAt: me.serverMemberExpiresAt)
        } catch {
            // 网络失败沿用本地已有会员状态
        }
    }

    var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(v)（\(b)）"
    }

    var filters: [String] {
        ["全部", "星标"] + facets.map { $0.name }
    }

    var filteredSpots: [Spot] {
        var list = spots
        if filter == "星标" {
            list = list.filter { $0.starOn || (($0.starredMedia ?? 0) > 0) }
        } else if filter != "全部" {
            list = list.filter { $0.speciesList.contains(filter) }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter { s in
                var hay = [s.name, s.place ?? "", s.speciesList.joined(separator: " ")]
                for m in s.items {
                    hay.append(m.title ?? "")
                    hay.append(m.species ?? "")
                    hay.append(m.note ?? "")
                }
                return hay.joined(separator: " ").lowercased().contains(q)
            }
        }
        var out = sorted(list)
        // 本次导入碰到的相册临时置顶：新建的、以及「素材追加进已有相册」的都算，
        // 用户刚导完都能在第一条看到「东西进到哪了」
        let fresh = Set(activeFreshKeys + activeBumpKeys)
        if !fresh.isEmpty {
            // 「无定位照片/视频」不参与置顶，它永远在最后
            let head = out.filter { fresh.contains($0.key) && !$0.isNoGps }
            if !head.isEmpty {
                out = head + out.filter { !(fresh.contains($0.key) && !$0.isNoGps) }
            }
        }
        // 无定位相册置底：它是个收纳盒，不参与三档排序。放在置顶之后做，
        // 否则刚导完的相册会被上面那段顶到第一条去。
        let tail = out.filter { $0.isNoGps }
        if !tail.isEmpty { out = out.filter { !$0.isNoGps } + tail }
        return out
    }

    /// 有效的新建标记（超过 5 分钟自动失效，避免长期打乱排序）
    private var activeFreshKeys: [String] {
        guard Date().timeIntervalSince(freshStamp) < 300 else { return [] }
        return freshSpotKeys
    }

    /// 有效的「追加素材」标记：只影响排序，不影响角标
    private var activeBumpKeys: [String] {
        guard Date().timeIntervalSince(bumpStamp) < 300 else { return [] }
        return bumpedSpotKeys
    }

    func markFreshSpot(_ key: String) {
        // 上一批已经过期就先清空：否则新导入会把几小时前的「新建」标记一起复活，
        // 那些相册会莫名其妙又置顶、又打角标
        if Date().timeIntervalSince(freshStamp) >= 300 { freshSpotKeys.removeAll() }
        freshStamp = Date()
        if !freshSpotKeys.contains(key) { freshSpotKeys.append(key) }
    }

    /// 新导入的素材落进了已存在的相册：效果等同于「刚新建」，同样临时置顶
    func markBumpedSpot(_ key: String) {
        if Date().timeIntervalSince(bumpStamp) >= 300 { bumpedSpotKeys.removeAll() }
        bumpStamp = Date()
        if !bumpedSpotKeys.contains(key) { bumpedSpotKeys.append(key) }
    }

    func isFreshSpot(_ spot: Spot) -> Bool {
        activeFreshKeys.contains(spot.key)
    }

    /// 与服务端 `/api/spots` 的 sort 规则一致；Swift 的 sort 不稳定，
    /// 所以用原始下标兜底，保证「素材最多 / 星标优先」里的并列项顺序不乱跳。
    private func sorted(_ list: [Spot]) -> [Spot] {
        switch sort {
        case .latest:
            return list.enumerated().sorted { a, b in
                let al = a.element.latest ?? "", bl = b.element.latest ?? ""
                return al == bl ? a.offset < b.offset : al > bl
            }.map(\.element)
        case .items:
            return list.enumerated().sorted { a, b in
                let ac = a.element.count, bc = b.element.count
                return ac == bc ? a.offset < b.offset : ac > bc
            }.map(\.element)
        case .star:
            return list.enumerated().sorted { a, b in
                let av = a.element.isStarred ? 1 : 0
                let bv = b.element.isStarred ? 1 : 0
                return av == bv ? a.offset < b.offset : av > bv
            }.map(\.element)
        }
    }

    func setSort(_ next: SpotSort) {
        guard sort != next else { return }
        sort = next
        UserDefaults.standard.set(next.rawValue, forKey: "fs_sort")
    }

    func setAlbumLayout(_ next: AlbumLayout) {
        guard albumLayout != next else { return }
        albumLayout = next
        UserDefaults.standard.set(next.rawValue, forKey: "fs_albumLayout")
    }

    // MARK: - 生命周期

    /// App Store 截屏入口：优先读环境变量 FS_SHOT，其次读启动参数 -FS_SHOT <name>（UserDefaults 参数域）。
    /// Release 构建恒为 nil。
    static var storeShot: String? {
        #if DEBUG
        let v = ProcessInfo.processInfo.environment["FS_SHOT"]
            ?? UserDefaults.standard.string(forKey: "FS_SHOT")
        guard let v, !v.isEmpty else { return nil }
        return v
        #else
        return nil
        #endif
    }

    #if DEBUG
    private func bootForStoreShot(_ shot: String) async {
        token = "store-shot"
        // App Store 截图：按生产账号 13819689763（id=5）的真实数据，手机号脱敏展示
        let acc = Account(id: 5, name: "钓友2684", phone: "188****0000", role: "普通用户",
                          mustChangePwd: 0, mediaToken: nil, member: false, memberPlan: "",
                          memberExpired: false, memberExpiresAt: 0)
        account = acc
        SyncService.shared.setMembership(active: false, expired: false)
        await SyncService.shared.activate(accountId: 5)
        spots = SyncService.shared.spots
        rebuildFacets()
        switch shot {
        case "detail":
            openedSpot = spots.first(where: { $0.uuid == "52e4e6d9f30c40eb9e4342159fec86e5" }) ?? spots.first
        case "map":
            tab = .map
        case "mine":
            tab = .mine
        case "membership":
            tab = .mine
            showMembership = true
        default:
            tab = .album
        }
        isBooting = false
    }
    #endif

    func boot() async {
        #if DEBUG
        // App Store 截屏专用（仅模拟器 Debug 构建，FS_SHOT 环境变量/启动参数）：
        // 不联网、不读 Keychain，直接用注入沙箱的本地快照渲染真实界面。
        if let shot = AppState.storeShot {
            await bootForStoreShot(shot)
            return
        }
        #endif
        defer { isBooting = false }
        guard let saved = Keychain.read("fs_token") else {
            DebugLog.info("启动：未登录")
            return
        }
        APIClient.shared.token = saved
        token = saved
        do {
            // 启动只等一个必要的 /api/me：快速失败，不能 15s×3 把呼吸 logo 挂住
            let me: Account = try await APIClient.shared.get("/api/me", attempts: 1, timeout: 8)
            account = me
            APIClient.shared.mediaToken = me.mediaToken
            MembershipStore.shared.accountId = me.id
            MembershipStore.shared.setServerMember(me.isMemberAccount, plan: me.serverMemberPlan,
                                                   expired: me.serverMemberExpired,
                                                   expiresAt: me.serverMemberExpiresAt)
            AccountMediaCache.recordAccount(me.id)
            mustChangePwd = (me.mustChangePwd ?? 0) == 1
            DebugLog.info("启动：登录态恢复成功 user=\(me.id) mustChangePwd=\(mustChangePwd)")
            // 续期后的 token 同步给面容登录的存档
            if faceIDEnabled { Keychain.save(saved, for: "fs_bio_token") }
            if !mustChangePwd {
                // 本地缓存同步读取（activate 内部已改为网络同步放后台），首屏立刻可进
                SyncService.shared.setMembership(active: MembershipStore.shared.isMember,
                                                 expired: MembershipStore.shared.isExpiredMember)
                await loadSpots()
                DebugLog.info("启动：本地钓点加载完成 count=\(spots.count)")
                // 上次没传完的任务，登录态恢复后立刻续传
                UploadManager.shared.activate(accountId: me.id)
                ShareManager.shared.activate(accountId: me.id)
                // isBooting 由 defer 置 false 之前先处理冷启动深链，否则会被 guard 挡住
                isBooting = false
                processPendingShareIfNeeded()
                // StoreKit 权益核对可能较慢，放后台，不挡启动
                Task { @MainActor in
                    await MembershipStore.shared.refreshEntitlements()
                    SyncService.shared.retryProvisionalNamesIfNeeded(force: true)
                }
            }
        } catch let error as APIError {
            DebugLog.warn("启动：登录态恢复失败 \(error.localizedDescription)")
            // 仅 token 明确失效才清登录态；断网/超时保留 token，下次启动还能恢复
            if case .unauthorized = error {
                Keychain.delete("fs_token")
                Keychain.delete("fs_bio_token")
            }
            APIClient.shared.token = nil
            token = nil
            account = nil
        } catch {
            DebugLog.warn("启动：登录态恢复失败 \(error.localizedDescription)")
            APIClient.shared.token = nil
            token = nil
            account = nil
        }
    }

    // MARK: - 面容登录

    /// 登录页是否提供「面容登录」入口
    var canUseFaceIDLogin: Bool {
        faceIDEnabled && (Keychain.read("fs_bio_token")?.isEmpty == false)
    }

    /// 从「我的 → 登录方式」开启：先过一遍系统面容验证，再把当前登录态存进 Keychain
    func enableFaceID() async throws {
        guard let current = token, !current.isEmpty else {
            throw BiometricError.unavailable("请先登录后再开启\(BiometricAuth.loginMethodName)")
        }
        try await BiometricAuth.authenticate(reason: "开启小包钓点面容登录")
        Keychain.save(current, for: "fs_bio_token")
        UserDefaults.standard.set(true, forKey: "fs_faceIDEnabled")
        faceIDEnabled = true
    }

    func disableFaceID() {
        Keychain.delete("fs_bio_token")
        UserDefaults.standard.set(false, forKey: "fs_faceIDEnabled")
        faceIDEnabled = false
    }

    /// 登录页用面容 ID 恢复上次的账号会话
    func loginWithFaceID() async throws {
        guard faceIDEnabled, let saved = Keychain.read("fs_bio_token"), !saved.isEmpty else {
            throw BiometricError.unavailable("请先登录并在「我的 → 登录方式」中开启\(BiometricAuth.loginMethodName)")
        }
        try await BiometricAuth.authenticate(reason: "登录小包钓点")
        APIClient.shared.token = saved
        do {
            let me: Account = try await APIClient.shared.get("/api/me")
            token = saved
            account = me
            resetSpeciesCandidates()
            APIClient.shared.mediaToken = me.mediaToken
            MembershipStore.shared.accountId = me.id
            MembershipStore.shared.setServerMember(me.isMemberAccount, plan: me.serverMemberPlan,
                                                   expired: me.serverMemberExpired,
                                                   expiresAt: me.serverMemberExpiresAt)
            AccountMediaCache.recordAccount(me.id)
            Keychain.save(saved, for: "fs_token")
            mustChangePwd = (me.mustChangePwd ?? 0) == 1
            justLoggedIn = true
            if !mustChangePwd {
                SyncService.shared.setMembership(active: MembershipStore.shared.isMember,
                                                 expired: MembershipStore.shared.isExpiredMember)
                await loadSpots()
                UploadManager.shared.activate(accountId: me.id)
                ShareManager.shared.activate(accountId: me.id)
                processPendingShareIfNeeded()
                Task { @MainActor in
                    await MembershipStore.shared.refreshEntitlements()
                }
            }
        } catch let e as APIError {
            APIClient.shared.token = nil
            // 只有服务端明确判定 token 失效时才让面容登录失效；断网时保留，下次还能试
            if case .unauthorized = e { Keychain.delete("fs_bio_token") }
            throw e
        } catch {
            APIClient.shared.token = nil
            throw error
        }
    }

    // MARK: - 登录与注册

    /// 四种入口（密码登录 / 验证码登录 / 注册 / 找回密码）拿到的都是同一份
    /// {token, account}，登录态收口在这里，避免每个入口各写一遍。
    private func applyAuth(_ resp: LoginResponse) async {
        DebugLog.info("登录成功 user=\(resp.account.id) mustChangePwd=\((resp.account.mustChangePwd ?? 0) == 1)")
        APIClient.shared.token = resp.token
        APIClient.shared.mediaToken = resp.account.mediaToken
        token = resp.token
        account = resp.account
        resetSpeciesCandidates()
        if let dt = resp.deviceToken, !dt.isEmpty { DeviceTrust.save(dt) }
        MembershipStore.shared.accountId = resp.account.id
        MembershipStore.shared.setServerMember(resp.account.isMemberAccount, plan: resp.account.serverMemberPlan,
                                               expired: resp.account.serverMemberExpired,
                                               expiresAt: resp.account.serverMemberExpiresAt)
        AccountMediaCache.recordAccount(resp.account.id)
        Keychain.save(resp.token, for: "fs_token")
        if faceIDEnabled { Keychain.save(resp.token, for: "fs_bio_token") }
        mustChangePwd = (resp.account.mustChangePwd ?? 0) == 1
        justLoggedIn = true
        if !mustChangePwd {
            SyncService.shared.setMembership(active: MembershipStore.shared.isMember,
                                             expired: MembershipStore.shared.isExpiredMember)
            await loadSpots()
            UploadManager.shared.activate(accountId: resp.account.id)
            ShareManager.shared.activate(accountId: resp.account.id)
            processPendingShareIfNeeded()
            Task { @MainActor in
                await MembershipStore.shared.refreshEntitlements()
            }
        }
    }

    @discardableResult
    func login(phone: String, password: String, captchaPass: String?,
               deviceToken: String? = nil) async throws -> LoginResponse {
        var body: [String: Any] = [
            "phone": phone,
            "password": password,
            "captchaPass": captchaPass ?? "",
        ]
        if let deviceToken, !deviceToken.isEmpty { body["deviceToken"] = deviceToken }
        let resp: LoginResponse = try await APIClient.shared.post("/api/auth/login", json: body)
        await applyAuth(resp)
        return resp
    }

    @discardableResult
    func loginSMS(phone: String, code: String) async throws -> LoginResponse {
        let resp: LoginResponse = try await APIClient.shared.post("/api/auth/login-sms", json: [
            "phone": phone,
            "code": code,
        ])
        await applyAuth(resp)
        return resp
    }

    @discardableResult
    func register(phone: String, code: String, password: String) async throws -> LoginResponse {
        // 昵称由后端自动分配（钓友xxxx），与网页端一致；注册后可在「用户」里改
        let resp: LoginResponse = try await APIClient.shared.post("/api/auth/register", json: [
            "name": "",
            "phone": phone,
            "password": password,
            "password2": password,
            "smsCode": code,
        ])
        await applyAuth(resp)
        if resp.autoName == true, !resp.account.name.isEmpty {
            showToast("注册成功，昵称「\(resp.account.name)」")
        }
        return resp
    }

    @discardableResult
    func resetBySMS(phone: String, code: String, password: String) async throws -> LoginResponse {
        let resp: LoginResponse = try await APIClient.shared.post("/api/auth/reset-by-sms", json: [
            "phone": phone,
            "code": code,
            "password": password,
            "password2": password,
        ])
        await applyAuth(resp)
        return resp
    }

    /// 首次登录被要求改密（管理员重置过密码）：改完服务端会重新签发 token
    func changePassword(old: String, new: String) async throws {
        let resp: LoginResponse = try await APIClient.shared.post("/api/me/password", json: [
            "oldPassword": old,
            "password": new,
        ])
        await applyAuth(resp)
    }

    func logout() {
        DebugLog.info("退出登录 user=\(account?.id ?? 0)")
        UploadManager.shared.suspend()
        ShareManager.shared.suspend()
        SyncService.shared.suspend()
        pendingShare = nil
        shareImporting = false
        Keychain.delete("fs_token")
        APIClient.shared.token = nil
        APIClient.shared.mediaToken = nil
        token = nil
        account = nil
        MembershipStore.shared.resetForLogout()
        mustChangePwd = false
        resetSpeciesCandidates()
        spots = []
        facets = []
        openedSpot = nil
        tab = .album
        query = ""
        filter = "全部"
    }

    /// 注销账号：服务端删除账号与云端数据后，清空本机全部缓存并回到登录页。
    func deleteAccount() async {
        guard token != nil else { return }
        do {
            let _: SimpleOK = try await APIClient.shared.delete("/api/me")
            logout()
            AppEnvironmentReset.resetLocalDataForAccountDeletion()
            showToast("账号已注销")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - 数据

    func loadSpots() async {
        guard token != nil else { return }
        // 本地优先：先把本地库里的内容贴上去，界面立刻可用（断网也能翻相册）
        spots = SyncService.shared.spots
        loading = spots.isEmpty
        if let accId = account?.id {
            await SyncService.shared.activate(accountId: accId)
        }
        applySyncResult()
        loading = false
    }

    /// 同步/本地变更之后把派生结果搬进 UI 状态
    func applySyncResult() {
        spots = SyncService.shared.spots
        rebuildFacets()
        if let open = openedSpot {
            let key = open.uuid ?? ""
            let fresh = key.isEmpty
                ? spots.first(where: { open.id != 0 && $0.id == open.id })
                : spots.first(where: { $0.uuid == key })
            if let fresh = fresh {
                openedSpot = fresh
            } else {
                openedSpot = nil
            }
        }
    }

    private func rebuildFacets() {
        var counter: [String: Int] = [:]
        for s in spots {
            for n in s.speciesList { counter[n, default: 0] += 1 }
        }
        facets = counter.map { SpeciesFacet(name: $0.key, count: $0.value) }
            .sorted { $0.count > $1.count }
    }

    /// 本地改完 → 入队 → 后台同步；返回值表示本地是否已经生效
    @discardableResult
    private func pushLocal(spot: Spot, fields: [String: Any]) -> Bool {
        guard canEdit(spot) else {
            showToast("会员已到期，云端素材仅支持查看和下载")
            return false
        }
        guard let uuid = spot.uuid, !uuid.isEmpty else {
            showToast("这条数据还没同步好，请稍后重试")
            return false
        }
        _ = SyncService.shared.localUpdateSpot(uuid: uuid, fields: fields)
        applySyncResult()
        Task { await SyncService.shared.syncNow(); applySyncResult() }
        return true
    }

    /// 修改照片显示方向（仅元数据，不改写原文件）。
    /// 队列中还没上传的素材记在当前任务上，随完成接口提交；已入库素材走同步队列。
    func setMediaOrientation(_ media: MediaItem, rotation: Int, flip: Int) {
        let r = MediaTransform.normalize(rotation)
        let f = flip != 0 ? 1 : 0
        guard canEdit(media) else {
            showToast("会员已到期，云端素材仅支持查看和下载")
            return
        }
        if let uuid = media.uuid, !uuid.isEmpty {
            UploadManager.shared.setLocalOrientation(mediaUuid: uuid, rotation: r, flip: f)
            if SyncService.shared.hasMedia(uuid: uuid) {
                _ = SyncService.shared.localUpdateMedia(uuid: uuid,
                                                        fields: ["rotation": r, "flip": f])
                applySyncResult()
                Task { await SyncService.shared.syncNow(); applySyncResult() }
            }
        } else {
            // 兜底：旧数据没有 uuid 时按 id 找快照里的 uuid 尽力更新
            applySyncResult()
        }
    }

    @discardableResult
    private func pushLocal(media: MediaItem, fields: [String: Any]) -> Bool {
        guard canEdit(media) else {
            showToast("会员已到期，云端素材仅支持查看和下载")
            return false
        }
        guard let uuid = media.uuid, !uuid.isEmpty else {
            showToast("这条素材还没同步好，请稍后重试")
            return false
        }
        _ = SyncService.shared.localUpdateMedia(uuid: uuid, fields: fields)
        applySyncResult()
        Task { await SyncService.shared.syncNow(); applySyncResult() }
        return true
    }

    func refreshSpot(_ id: Int) async {
        applySyncResult()
        await SyncService.shared.syncNow()
        applySyncResult()
    }

    func toggleStar(_ spot: Spot) async {
        if pushLocal(spot: spot, fields: ["star": !spot.starOn]) {
            showToast(spot.starOn ? "已取消星标" : "已加星标")
        }
    }

    func toggleMediaStar(spotID: Int, media: MediaItem) async {
        if pushLocal(media: media, fields: ["star": !media.starOn]) { }
    }

    func renameSpot(_ spot: Spot, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != spot.name else { return }
        guard trimmed.count <= 20 else { showToast("名称需为 1–20 字"); return }
        if pushLocal(spot: spot, fields: ["name": trimmed]) { showToast("已改名") }
    }

    func deleteSpot(_ spot: Spot) async {
        guard canEdit(spot) else { showToast("会员已到期，云端素材仅支持查看和下载"); return }
        guard let uuid = spot.uuid, !uuid.isEmpty else { showToast("这条数据还没同步好"); return }
        // 先停掉这个相册还没传完的任务：否则相册删了，队列还在把里面的素材往上送，
        // 服务端会按 spotUuid 把钓点重新建出来
        UploadManager.shared.cancelPending(forSpot: uuid)
        // 相册删了，本机那几张压缩版也没用了
        for m in spot.items {
            OriginalStore.remove(for: m)
            if let u = m.uuid, !u.isEmpty { LocalPreview.removePoster(mediaUuid: u) }
            LocalPreview.removePhotoPreviews(for: m)
        }
        _ = SyncService.shared.localDeleteSpot(uuid: uuid)
        if openedSpot?.uuid == uuid { openedSpot = nil }
        applySyncResult()
        showToast("已删除相册")
        Task { await SyncService.shared.syncNow(); applySyncResult() }
    }

    func deleteMedia(_ media: MediaItem, spotID: Int) async {
        guard canEdit(media) else { showToast("会员已到期，云端素材仅支持查看和下载"); return }
        guard let uuid = media.uuid, !uuid.isEmpty else { showToast("这条素材还没同步好"); return }
        OriginalStore.remove(for: media)
        LocalPreview.removePoster(mediaUuid: uuid)
        LocalPreview.removePhotoPreviews(for: media)
        _ = SyncService.shared.localDeleteMedia(uuid: uuid)
        applySyncResult()
        showToast("已删除")
        Task { await SyncService.shared.syncNow(); applySyncResult() }
    }

    // MARK: - 编辑（鱼种 / 备注 / 素材）

    func loadSpeciesCandidates() async {
        guard speciesCandidates.isEmpty else { return }
        do {
            let r: SpeciesSuggestions = try await APIClient.shared.get("/api/species/suggestions")
            serverSpeciesCandidates = r.items
            speciesCandidates = mergeSpeciesCandidates(r.items)
        } catch {
            // 候选拉不到不阻塞：本机添加过的鱼种仍然可用，也可以继续手动输入
            speciesCandidates = mergeSpeciesCandidates([])
        }
    }

    /// 本机按账号保存鱼种添加次数：非会员不同步云端，也能记住手动输入过的鱼种。
    private var speciesUsageKey: String {
        "fs_species_usage_\(account?.id ?? 0)"
    }

    private func localSpeciesUsage() -> [String: Int] {
        let raw = UserDefaults.standard.dictionary(forKey: speciesUsageKey) as? [String: Int] ?? [:]
        var out: [String: Int] = [:]
        for (name, count) in raw {
            let clean = SpeciesRules.clean(name)
            guard !clean.isEmpty, count > 0 else { continue }
            out[clean, default: 0] += count
        }
        return out
    }

    /// 用户每添加一次鱼种，本机次数 +1；下一次打开候选即排到前面。
    private func recordLocalSpeciesUse(_ names: [String]) {
        let clean = SpeciesRules.normalize(names)
        guard !clean.isEmpty else { return }
        var usage = localSpeciesUsage()
        for name in clean { usage[name, default: 0] += 1 }
        UserDefaults.standard.set(usage, forKey: speciesUsageKey)
        speciesCandidates = mergeSpeciesCandidates(serverSpeciesCandidates)
    }

    /// 合并服务端候选与本机添加记录：
    /// 用过的（服务端用过或本机加过）排在前面，按次数从多到少；未用过的内置库保持原顺序。
    private func mergeSpeciesCandidates(_ server: [SpeciesItem]) -> [SpeciesItem] {
        let usage = localSpeciesUsage()
        var order: [String] = []
        var counts: [String: Int] = [:]
        var used: [String: Bool] = [:]

        for item in server {
            let name = SpeciesRules.clean(item.name)
            guard !name.isEmpty, counts[name] == nil else { continue }
            order.append(name)
            counts[name] = max(item.count ?? 0, usage[name] ?? 0)
            used[name] = item.isUsed || (usage[name] ?? 0) > 0
        }
        // 本机手动输入过的自定义鱼种（服务端库里没有的）也加入常见鱼种
        for name in usage.keys.sorted() where counts[name] == nil {
            order.append(name)
            counts[name] = usage[name] ?? 0
            used[name] = true
        }

        let indexed = order.enumerated().map { (idx: $0.offset, name: $0.element) }
        let usedItems = indexed.filter { used[$0.name] ?? false }.sorted { a, b in
            let ac = counts[a.name] ?? 0, bc = counts[b.name] ?? 0
            if ac != bc { return ac > bc }
            return a.idx < b.idx
        }
        let allItems = indexed.filter { !(used[$0.name] ?? false) }
        return (usedItems + allItems).map { entry in
            SpeciesItem(name: entry.name, count: counts[entry.name] ?? 0, used: used[entry.name] ?? false)
        }
    }

    private func resetSpeciesCandidates() {
        speciesCandidates = []
        serverSpeciesCandidates = []
    }

    func setSpotSpecies(_ spot: Spot, species: [String]) async {
        // 输入里可能夹着「鲫鱼、鲤鱼」这种一串：先拆成一个个干净的名字再上报
        let list = SpeciesRules.normalize(species)
        let old = SpeciesRules.normalize(spot.speciesList)
        let added = list.filter { !old.contains($0) }
        let text = SpeciesRules.line(list)
        if pushLocal(spot: spot, fields: ["species": list]) {
            recordLocalSpeciesUse(added)
            showToast(text.isEmpty ? "已清空鱼种" : "鱼种已设置为 \(text)")
        }
    }

    func setSpotNote(_ spot: Spot, note: String) async {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 200 else { showToast("备注最多 200 字"); return }
        if pushLocal(spot: spot, fields: ["note": text]) {
            showToast(text.isEmpty ? "已清空备注" : "备注已保存")
        }
    }

    func renameMedia(_ media: MediaItem, in spot: Spot, to title: String) async {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...20).contains(text.count) else { showToast("名称需为 1–20 字"); return }
        if pushLocal(media: media, fields: ["title": text]) { showToast("已保存新名称") }
    }

    func setMediaNote(_ media: MediaItem, in spot: Spot, note: String) async {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 200 else { showToast("备注最多 200 字"); return }
        if pushLocal(media: media, fields: ["note": text]) {
            showToast(text.isEmpty ? "已清空备注" : "备注已保存")
        }
    }

    func setMediaSpecies(_ media: MediaItem, in spot: Spot, species: [String]) async {
        let list = SpeciesRules.normalize(species)
        let old = SpeciesRules.split(media.species)
        let added = list.filter { !old.contains($0) }
        let text = SpeciesRules.line(list)
        if pushLocal(media: media, fields: ["species": list]) {
            recordLocalSpeciesUse(added)
            showToast(text.isEmpty ? "已清空鱼种" : "鱼种已设置为 \(text)")
        }
    }

    /// 星标素材：本地先翻转，避免整表重拉导致缩略图闪
    func toggleMediaStarInPlace(_ media: MediaItem, in spot: Spot) async {
        if pushLocal(media: media, fields: ["star": !media.starOn]) { }
    }

    /// 删除单条素材；钓点被删空时返回 true，调用方需要关闭详情页
    @discardableResult
    func removeMedia(_ media: MediaItem, from spot: Spot) async -> Bool {
        guard canEdit(media) else { showToast("会员已到期，云端素材仅支持查看和下载"); return false }
        guard let uuid = media.uuid, !uuid.isEmpty else { showToast("这条素材还没同步好"); return false }
        OriginalStore.remove(for: media)
        LocalPreview.removePoster(mediaUuid: uuid)
        LocalPreview.removePhotoPreviews(for: media)
        _ = SyncService.shared.localDeleteMedia(uuid: uuid)
        applySyncResult()
        let gone = !spots.contains { $0.uuid == spot.uuid }
        showToast(gone ? "已删除，钓点已空一并移除" : "已删除")
        if gone { openedSpot = nil }
        Task { await SyncService.shared.syncNow(); applySyncResult() }
        return gone
    }

    private func replace(_ spotID: Int, _ transform: (Spot) -> Spot) {
        if let i = spots.firstIndex(where: { $0.id == spotID }) {
            spots[i] = transform(spots[i])
        }
        if openedSpot?.id == spotID, let o = openedSpot {
            openedSpot = transform(o)
        }
    }

    private func updateMedia(_ spotID: Int, _ mediaID: Int, _ transform: (MediaItem) -> MediaItem) {
        replace(spotID) { spot in
            let list = spot.items.map { $0.id == mediaID ? transform($0) : $0 }
            return spot.with(media: list)
        }
    }

    // MARK: - 分享深链导入（fishspot://share/<token>，测试版为 fishspot-test://）

    /// 分享页点「在app里打开」/ 定位 / 导航时通过自定义 scheme 唤起 App。
    /// 生产版与测试版各自注册不同的 scheme（Info.plist 的 FS_URL_SCHEME），互不串台。
    func handleIncomingURL(_ url: URL) {
        let rawScheme = (Bundle.main.object(forInfoDictionaryKey: "FS_URL_SCHEME") as? String ?? "fishspot")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let expected = rawScheme.isEmpty ? "fishspot" : rawScheme
        guard url.scheme?.lowercased() == expected else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = (comps?.host ?? "").lowercased()
        let parts = (comps?.path ?? "").split(separator: "/").map(String.init)
        var token = ""
        if host == "share" {
            token = parts.first ?? ""
        } else if parts.first?.lowercased() == "share" {
            token = parts.count > 1 ? parts[1] : ""
        }
        guard token.range(of: "^[A-Za-z0-9_-]{4,80}$", options: .regularExpression) != nil else {
            return
        }
        let action = comps?.queryItems?.first(where: { $0.name == "action" })?.value
        DebugLog.info("收到分享深链 token=\(token) action=\(action ?? "open")")
        pendingShare = (token, action)
        processPendingShareIfNeeded()
    }

    /// 登录/启动完成后处理暂存的分享深链
    func processPendingShareIfNeeded() {
        guard !isBooting, account != nil, !mustChangePwd,
              !shareImporting, let pending = pendingShare else { return }
        pendingShare = nil
        shareImporting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.importSharedSpot(token: pending.token, action: pending.action)
            self.shareImporting = false
            self.processPendingShareIfNeeded()
        }
    }

    private func importSharedSpot(token: String, action: String?) async {
        if MembershipStore.shared.isMember {
            await importShareForMember(token: token, action: action)
        } else {
            await importShareLocally(token: token, action: action)
        }
    }

    private func importShareForMember(token: String, action: String?) async {
        do {
            let resp = try await APIClient.shared.importShareCloud(token: token)
            func findTarget() -> Spot? {
                if let uuid = resp.spotUuid, !uuid.isEmpty,
                   let hit = spots.first(where: { $0.uuid == uuid }) {
                    return hit
                }
                if let sid = resp.spotId, sid > 0,
                   let hit = spots.first(where: { $0.id == sid }) {
                    return hit
                }
                return nil
            }
            await SyncService.shared.syncNow()
            applySyncResult()
            var target = findTarget()
            if target == nil {
                await loadSpots()
                target = findTarget()
            }
            // 同步刚落库/服务端返回稍有延迟时再重试几次，确保一定能进入详情页
            var attempt = 0
            while target == nil && attempt < 3 {
                attempt += 1
                try? await Task.sleep(nanoseconds: 500_000_000)
                await SyncService.shared.syncNow()
                applySyncResult()
                target = findTarget()
                if target == nil {
                    await loadSpots()
                    target = findTarget()
                }
            }
            DebugLog.info("分享导入（会员）token=\(token) sid=\(resp.spotId ?? 0) uuid=\(resp.spotUuid ?? "") found=\(target != nil)")
            if resp.duplicate == true {
                showToast("该钓点已在你的相册中")
            } else {
                showToast("已添加到相册")
            }
            if let target {
                if resp.duplicate != true { markFreshSpot(target.key) }
                openImportedSpot(target, action: action)
            } else {
                showToast("已导入，请在相册中查看")
            }
        } catch {
            DebugLog.warn("分享导入（会员）失败 token=\(token) err=\(error.localizedDescription)")
            showToast(error.localizedDescription)
        }
    }

    private func importShareLocally(token: String, action: String?) async {
        guard let accId = account?.id else {
            pendingShare = (token, action)
            return
        }
        let mapKey = "fs_importedShares_\(accId)"
        do {
            let payload = try await APIClient.shared.getShareImport(token: token)
            guard let info = payload.spot else {
                showToast("分享内容不存在")
                return
            }
            if let uuid = importedShareMap(mapKey)[token],
               let existing = spots.first(where: { $0.uuid == uuid }) {
                showToast("该钓点已在你的相册中")
                openImportedSpot(existing, action: action)
                return
            }
            let name = (info.name ?? "未命名钓点").trimmingCharacters(in: .whitespacesAndNewlines)
            let lat: Double? = (info.lat ?? 0) == 0 ? nil : info.lat
            let lng: Double? = (info.lng ?? 0) == 0 ? nil : info.lng
            if let la = lat, let ln = lng,
               let existing = spots.first(where: {
                   $0.name == name && abs(($0.lat ?? 999) - la) <= 0.002
                       && abs(($0.lng ?? 999) - ln) <= 0.002
               }) {
                recordImportedShare(mapKey, token: token, spotUuid: existing.uuid ?? "")
                showToast("该钓点已在你的相册中")
                openImportedSpot(existing, action: action)
                return
            }

            let allMedia = info.media ?? []
            let ready = allMedia.filter { m in
                let isVideo = (m.kind ?? "photo") == "video"
                guard (m.status ?? "") == "ready" else { return false }
                if isVideo { return !(m.play_key ?? "").isEmpty }
                let view = nonEmpty(m.view_key) ?? nonEmpty(m.thumb_key) ?? ""
                return !view.isEmpty
            }
            if !allMedia.isEmpty && ready.isEmpty {
                showToast("分享素材还在处理中，请稍后再试")
                return
            }

            let kind: String? = (lat == nil || lng == nil) ? SpotRules.noGpsKind : info.kind
            let spotUuid = SyncService.shared.localCreateSpot(
                name: name.isEmpty ? "未命名钓点" : name,
                lat: lat, lng: lng,
                place: info.place ?? "", note: info.note ?? "",
                species: SpeciesRules.normalize(info.species ?? []),
                kind: kind)
            var added: [(uuid: String, url: URL, isVideo: Bool)] = []
            for m in ready {
                let isVideo = (m.kind ?? "photo") == "video"
                let key: String
                if isVideo {
                    key = nonEmpty(m.play_key) ?? nonEmpty(m.storage_key) ?? ""
                } else {
                    key = nonEmpty(m.view_key) ?? nonEmpty(m.thumb_key)
                        ?? nonEmpty(m.storage_key) ?? ""
                }
                guard !key.isEmpty else { continue }
                let tmp = try await APIClient.shared.shareFileDownload(token: token, key: key)
                let mediaUuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                let ext: String
                if isVideo {
                    ext = "mp4"
                } else {
                    let e = (key as NSString).pathExtension.lowercased()
                    ext = (e == "png" || e == "webp" || e == "jpeg") ? e : "jpg"
                }
                guard let stored = OriginalStore.adoptLocal(source: tmp, mediaUuid: mediaUuid,
                                                             ext: ext, isVideo: isVideo) else {
                    try? FileManager.default.removeItem(at: tmp)
                    continue
                }
                _ = SyncService.shared.addLocalMedia(
                    spotUuid: spotUuid, mediaUuid: mediaUuid,
                    kind: isVideo ? "video" : "photo",
                    title: m.title ?? "",
                    shotAt: nil,
                    lat: m.lat ?? lat, lng: m.lng ?? lng,
                    species: SpeciesRules.normalize(m.species ?? []),
                    note: m.note, duration: m.duration, star: m.star ?? 0,
                    shotText: m.shot_at)
                added.append((mediaUuid, stored, isVideo))
            }
            if !ready.isEmpty && added.isEmpty {
                _ = SyncService.shared.localDeleteSpot(uuid: spotUuid)
                applySyncResult()
                showToast("分享素材下载失败，请稍后重试")
                return
            }
            recordImportedShare(mapKey, token: token, spotUuid: spotUuid)
            markFreshSpot(spotUuid)
            refreshLocalMedia()
            showToast("已添加到相册")
            if let s = spots.first(where: { $0.uuid == spotUuid }) {
                openImportedSpot(s, action: action)
            }
            if !added.isEmpty {
                for item in added {
                    Task { @MainActor [weak self] in
                        let poster = await LocalPreview.makePoster(mediaUuid: item.uuid,
                                                                   fileURL: item.url,
                                                                   isVideo: item.isVideo)
                        guard poster != nil else { return }
                        self?.refreshLocalMedia()
                    }
                }
            }
        } catch {
            DebugLog.warn("分享导入（本地）失败 token=\(token) err=\(error.localizedDescription)")
            showToast(error.localizedDescription)
        }
    }

    private func openImportedSpot(_ spot: Spot, action: String?) {
        DebugLog.info("打开导入的钓点 key=\(spot.key) action=\(action ?? "open")")
        if action == "locate" || action == "nav", spot.coordinate != nil {
            openedSpot = nil
            focusSpotKey = spot.key
            tab = .map
        } else {
            // 「在app里打开」/ 默认：直接进入该钓点的详情页
            tab = .album
            openedSpot = spot
        }
    }

    private func nonEmpty(_ s: String?) -> String? {
        let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    private func importedShareMap(_ key: String) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    private func recordImportedShare(_ key: String, token: String, spotUuid: String) {
        guard !spotUuid.isEmpty else { return }
        var map = importedShareMap(key)
        if map.count >= 200 {
            // 只保留最近约 100 条，避免 UserDefaults 无限增长
            for k in map.keys.prefix(map.count - 100) { map.removeValue(forKey: k) }
        }
        map[token] = spotUuid
        UserDefaults.standard.set(map, forKey: key)
    }

    // MARK: - 提示

    func showToast(_ text: String) {
        toast = text
        let current = text
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if self?.toast == current { self?.toast = nil }
        }
    }
}
