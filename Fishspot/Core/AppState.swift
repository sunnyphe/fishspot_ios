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
    @Published var spots: [Spot] = []
    @Published var facets: [SpeciesFacet] = []
    @Published var query: String = ""
    @Published var filter: String = "全部"
    @Published var listMode: Bool = false
    @Published var tab: MainTab = .album
    @Published var isBooting = true
    @Published var loading = false
    @Published var toast: String?
    @Published var openedSpot: Spot?
    @Published var showProfile = false
    @Published var showUpload = false
    @Published var justLoggedIn = false

    private(set) var token: String?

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
        return list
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
            await loadSpots()
        } catch {
            Keychain.delete("fs_token")
            APIClient.shared.token = nil
            token = nil
            account = nil
        }
    }

    func login(phone: String, password: String, captchaPass: String?) async throws {
        let resp: LoginResponse = try await APIClient.shared.post("/api/auth/login", json: [
            "phone": phone,
            "password": password,
            "captchaPass": captchaPass ?? "",
        ])
        APIClient.shared.token = resp.token
        APIClient.shared.mediaToken = resp.account.mediaToken
        token = resp.token
        account = resp.account
        Keychain.save(resp.token, for: "fs_token")
        justLoggedIn = true
        await loadSpots()
    }

    func logout() {
        Keychain.delete("fs_token")
        APIClient.shared.token = nil
        APIClient.shared.mediaToken = nil
        token = nil
        account = nil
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

extension Spot {
    /// 局部更新：星标、改名这类小改动不重新拉列表
    func with(star: Int? = nil, name: String? = nil) -> Spot {
        Spot(
            id: id,
            name: name ?? self.name,
            lat: lat,
            lng: lng,
            place: place,
            note: note,
            star: star ?? self.star,
            itemCount: itemCount,
            photoCount: photoCount,
            videoCount: videoCount,
            species: species,
            hasVideo: hasVideo,
            starredMedia: starredMedia,
            latest: latest,
            coverUrl: coverUrl,
            media: media
        )
    }
}
