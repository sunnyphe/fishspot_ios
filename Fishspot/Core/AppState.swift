import Foundation
import SwiftUI

enum MainTab: String, CaseIterable {
    case album = "相册"
    case map = "地图"
}

struct SimpleOK: Codable {
    let ok: Bool?
}

@MainActor
final class AppState: ObservableObject {
    @Published var account: Account?
    @Published var mustChangePwd = false
    @Published var spots: [Spot] = []
    @Published var facets: [SpeciesFacet] = []
    @Published var query: String = ""
    @Published var filter: String = "全部"
    @Published var listMode: Bool = false
    /// 排序：与网页 `?sort=` 三档一致，本地生效（列表已全量加载，切排序不必再打接口）
    @Published var sort: SpotSort = SpotSort(rawValue: UserDefaults.standard.string(forKey: "fs_sort") ?? "") ?? .latest
    /// 鱼种候选（接口按「最近使用」+「常见鱼种」给，不本地过滤）
    @Published var speciesCandidates: [SpeciesItem] = []
    @Published var tab: MainTab = .album
    @Published var isBooting = true
    @Published var loading = false
    @Published var toast: String?
    @Published var openedSpot: Spot?
    /// 从详情页「在地图中查看」跳过来时要居中的钓点
    @Published var focusSpotID: Int?
    @Published var showProfile = false
    @Published var showUpload = false
    @Published var justLoggedIn = false

    private(set) var token: String?

    init() {
        // 上传队列是单例，跑完一批（含被系统掐断后续传完成）时刷新相册
        UploadManager.shared.onBatchDone = { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                await self.loadSpots()
                self.showToast("上传完成 \(ok) 项")
            }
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
        return sorted(list)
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

    // MARK: - 生命周期

    func boot() async {
        defer { isBooting = false }
        guard let saved = Keychain.read("fs_token") else { return }
        APIClient.shared.token = saved
        token = saved
        do {
            let me: Account = try await APIClient.shared.get("/api/me")
            account = me
            APIClient.shared.mediaToken = me.mediaToken
            mustChangePwd = (me.mustChangePwd ?? 0) == 1
            if !mustChangePwd {
                await loadSpots()
                // 上次没传完的任务，登录态恢复后立刻续传
                UploadManager.shared.activate(accountId: me.id)
            }
        } catch {
            Keychain.delete("fs_token")
            APIClient.shared.token = nil
            token = nil
            account = nil
        }
    }

    // MARK: - 登录与注册

    /// 四种入口（密码登录 / 验证码登录 / 注册 / 找回密码）拿到的都是同一份
    /// {token, account}，登录态收口在这里，避免每个入口各写一遍。
    private func applyAuth(_ resp: LoginResponse) async {
        APIClient.shared.token = resp.token
        APIClient.shared.mediaToken = resp.account.mediaToken
        token = resp.token
        account = resp.account
        Keychain.save(resp.token, for: "fs_token")
        mustChangePwd = (resp.account.mustChangePwd ?? 0) == 1
        justLoggedIn = true
        if !mustChangePwd {
            await loadSpots()
            UploadManager.shared.activate(accountId: resp.account.id)
        }
    }

    @discardableResult
    func login(phone: String, password: String, captchaPass: String?) async throws -> LoginResponse {
        let resp: LoginResponse = try await APIClient.shared.post("/api/auth/login", json: [
            "phone": phone,
            "password": password,
            "captchaPass": captchaPass ?? "",
        ])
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
        UploadManager.shared.suspend()
        Keychain.delete("fs_token")
        APIClient.shared.token = nil
        APIClient.shared.mediaToken = nil
        token = nil
        account = nil
        mustChangePwd = false
        spots = []
        facets = []
        openedSpot = nil
        showProfile = false
        tab = .album
        query = ""
        filter = "全部"
    }

    // MARK: - 数据

    func loadSpots() async {
        guard token != nil else { return }
        loading = true
        defer { loading = false }
        do {
            let r: SpotsResponse = try await APIClient.shared.get("/api/spots")
            spots = r.spots
            facets = r.facets?.species ?? []
            if let open = openedSpot,
               let fresh = r.spots.first(where: { $0.id == open.id }) {
                openedSpot = fresh
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func refreshSpot(_ id: Int) async {
        do {
            let s: Spot = try await APIClient.shared.get("/api/spots/\(id)")
            if let i = spots.firstIndex(where: { $0.id == id }) {
                spots[i] = s
            }
            if openedSpot?.id == id {
                openedSpot = s
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func toggleStar(_ spot: Spot) async {
        let next = !spot.starOn
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/spots/\(spot.id)", json: ["star": next])
            if let i = spots.firstIndex(where: { $0.id == spot.id }) {
                spots[i] = spots[i].with(star: next ? 1 : 0)
            }
            if openedSpot?.id == spot.id {
                openedSpot = openedSpot?.with(star: next ? 1 : 0)
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func toggleMediaStar(spotID: Int, media: MediaItem) async {
        let next = !media.starOn
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/media/\(media.id)", json: ["star": next])
            await refreshSpot(spotID)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func renameSpot(_ spot: Spot, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != spot.name else { return }
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/spots/\(spot.id)", json: ["name": trimmed])
            if let i = spots.firstIndex(where: { $0.id == spot.id }) {
                spots[i] = spots[i].with(name: trimmed)
            }
            if openedSpot?.id == spot.id {
                openedSpot = openedSpot?.with(name: trimmed)
            }
            showToast("已改名")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func deleteSpot(_ spot: Spot) async {
        do {
            let _: SimpleOK = try await APIClient.shared.delete("/api/spots/\(spot.id)")
            spots.removeAll { $0.id == spot.id }
            if openedSpot?.id == spot.id { openedSpot = nil }
            showToast("已删除相册")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func deleteMedia(_ media: MediaItem, spotID: Int) async {
        do {
            let _: SimpleOK = try await APIClient.shared.delete("/api/media/\(media.id)")
            await refreshSpot(spotID)
            showToast("已删除")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    // MARK: - 编辑（鱼种 / 备注 / 素材）

    func loadSpeciesCandidates() async {
        guard speciesCandidates.isEmpty else { return }
        do {
            let r: SpeciesSuggestions = try await APIClient.shared.get("/api/species/suggestions")
            speciesCandidates = r.items
        } catch {
            // 候选拉不到不阻塞：用户可以手动输入
        }
    }

    /// 鱼种在库里是以「、」分隔的一句文本
    private func speciesText(_ list: [String]) -> String {
        list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "、")
    }

    func setSpotSpecies(_ spot: Spot, species: [String]) async {
        let text = speciesText(species)
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/spots/\(spot.id)", json: ["species": text])
            let list = species.filter { !$0.isEmpty }
            replace(spot.id) { $0.with(species: list) }
            showToast(text.isEmpty ? "已清空鱼种" : "鱼种已设置为 \(text)")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func setSpotNote(_ spot: Spot, note: String) async {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 200 else { showToast("备注最多 200 字"); return }
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/spots/\(spot.id)", json: ["note": text])
            replace(spot.id) { $0.with(note: text) }
            showToast(text.isEmpty ? "已清空备注" : "备注已保存")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func renameMedia(_ media: MediaItem, in spot: Spot, to title: String) async {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...20).contains(text.count) else { showToast("名称需为 1–20 字"); return }
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/media/\(media.id)", json: ["title": text])
            updateMedia(spot.id, media.id) { $0.with(title: text) }
            showToast("已保存新名称")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func setMediaNote(_ media: MediaItem, in spot: Spot, note: String) async {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 200 else { showToast("备注最多 200 字"); return }
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/media/\(media.id)", json: ["note": text])
            updateMedia(spot.id, media.id) { $0.with(note: text) }
            showToast(text.isEmpty ? "已清空备注" : "备注已保存")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func setMediaSpecies(_ media: MediaItem, in spot: Spot, species: [String]) async {
        let text = speciesText(species)
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/media/\(media.id)", json: ["species": text])
            updateMedia(spot.id, media.id) { $0.with(species: text) }
            await refreshSpot(spot.id)
            showToast(text.isEmpty ? "已清空鱼种" : "鱼种已设置为 \(text)")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    /// 星标素材：本地先翻转，避免整表重拉导致缩略图闪
    func toggleMediaStarInPlace(_ media: MediaItem, in spot: Spot) async {
        let next = !media.starOn
        updateMedia(spot.id, media.id) { $0.with(star: next ? 1 : 0) }
        do {
            let _: SimpleOK = try await APIClient.shared.patch("/api/media/\(media.id)", json: ["star": next])
            await refreshSpot(spot.id)
        } catch {
            updateMedia(spot.id, media.id) { $0.with(star: next ? 0 : 1) }
            showToast(error.localizedDescription)
        }
    }

    /// 删除单条素材；钓点被删空时返回 true，调用方需要关闭详情页
    @discardableResult
    func removeMedia(_ media: MediaItem, from spot: Spot) async -> Bool {
        do {
            let r: DeleteMediaResponse = try await APIClient.shared.delete("/api/media/\(media.id)")
            if r.spotDeleted == true {
                spots.removeAll { $0.id == spot.id }
                openedSpot = nil
                showToast("已删除，钓点已空一并移除")
                return true
            }
            await refreshSpot(spot.id)
            showToast("已删除")
            return false
        } catch {
            showToast(error.localizedDescription)
            return false
        }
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
