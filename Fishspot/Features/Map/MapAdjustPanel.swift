import MapKit
import SwiftUI

/// 地图页就地调整素材坐标时的会话状态。
///
/// 关键点：**不新开地图**。地图还是用户正在看的那个 MKMapView，
/// 只是叠上一个大头针、钓点中心和阈值圈，底部卡片换成素材条。
/// 这样用户在图上发现某个点标偏了，直接拖，视野、图层、比例尺都不变。
///
/// `@MainActor`：`mergeMeters` 读的是 SyncService 上的主线程隔离属性，
/// 这个会话只在 SwiftUI 视图里用，标注上去比到处传阈值干净。
@MainActor
struct AdjustSession {
    let spot: Spot
    let medias: [MediaItem]
    var index: Int
    var pin: CLLocationCoordinate2D
    var saving = false

    init?(spot: Spot, medias: [MediaItem]? = nil) {
        // 还只在手机上传队列里的素材没有服务端记录，坐标改在本地也传不上去；
        // 直接把它们排除，避免「保存成功」但什么都没发生
        let list = (medias ?? spot.items).filter { !$0.isLocalOnly }
        guard let first = list.first else { return nil }
        self.spot = spot
        self.medias = list
        self.index = 0
        self.pin = AdjustSession.pin(for: first, in: spot)
    }

    var current: MediaItem {
        medias[min(max(index, 0), medias.count - 1)]
    }

    /// 钓点中心：距离与拆分提示都以它为基准
    var center: CLLocationCoordinate2D? {
        guard let c = spot.coordinate else { return nil }
        return CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
    }

    var distance: Int {
        guard let c = center else { return 0 }
        return SpotRules.distanceMeters(c.latitude, c.longitude, pin.latitude, pin.longitude)
    }

    /// 拆分阈值由服务端 `/api/sync/rules` 下发（SyncService 缓存），取不到时 500 米
    var mergeMeters: Int { SyncService.shared.mergeMeters }

    var overflow: Bool { distance > mergeMeters }

    /// 素材自己没有 GPS 时退回钓点坐标，避免针跑到几内亚湾
    static func pin(for m: MediaItem, in spot: Spot) -> CLLocationCoordinate2D {
        let lat = m.lat ?? spot.lat ?? 0
        let lng = m.lng ?? spot.lng ?? 0
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    mutating func pick(_ m: MediaItem) {
        // 用 key（uuid）而不是 id：本地待上传素材的 id 都是 0
        guard let i = medias.firstIndex(where: { $0.key == m.key }) else { return }
        index = i
        pin = AdjustSession.pin(for: m, in: spot)
    }

    /// 恢复到这条素材保存前的位置
    mutating func restore() {
        pin = AdjustSession.pin(for: current, in: spot)
    }
}

/// 保存素材坐标：本地先落队列，再尝试上行，文案与两端（详情页 / 地图页）共用
@MainActor
enum MediaPositionSave {
    /// 返回给用户看的提示文案，以及是否已经落地（失败时界面应留在原地让用户重试）
    static func run(media: MediaItem,
                    pin: CLLocationCoordinate2D,
                    spot: Spot,
                    app: AppState) async -> (message: String, ok: Bool) {
        let target: [String: Double] = ["lat": pin.latitude, "lng": pin.longitude]

        let service = SyncService.shared
        let localOnly = service.localOnly

        // 非会员纯本地素材：没有服务端记录，直接改本地快照即可
        if localOnly {
            guard let uuid = media.uuid, !uuid.isEmpty, service.hasMedia(uuid: uuid) else {
                return ("这条素材不存在或已被删除", false)
            }
            _ = service.localUpdateMedia(uuid: uuid, fields: target)
            app.applySyncResult()
            return ("位置已保存", true)
        }

        // 会员已到期：云端素材只读；本地素材仍可调整位置
        if !service.canBackupToCloud {
            guard let uuid = media.uuid, !uuid.isEmpty, service.hasMedia(uuid: uuid) else {
                return ("这条素材不存在或已被删除", false)
            }
            if service.isLocalMedia(uuid: uuid) {
                _ = service.localUpdateMedia(uuid: uuid, fields: target)
                app.applySyncResult()
                return ("位置已保存", true)
            }
            return ("会员已到期，云端素材仅支持查看和下载", false)
        }

        // 还在上传队列里的素材：服务端没有这条记录，PATCH /api/media/0 只会失败。
        // 直接说明原因，别让用户以为保存成功了（本地队列也不存坐标，改了也没用）
        guard !media.isLocalOnly, media.id != 0,
              let uuid = media.uuid, !uuid.isEmpty,
              service.hasMedia(uuid: uuid) else {
            return ("素材还在上传，传完才能调整坐标", false)
        }

        // 断网也不丢：先写本地队列，界面立刻按新坐标算距离
        _ = service.localUpdateMedia(uuid: uuid, fields: target)
        app.applySyncResult()

        do {
            let r: MoveMediaResponse = try await APIClient.shared.patch("/api/media/\(media.id)", json: target)
            await app.loadSpots()
            await app.refreshSpot(spot.id)
            if r.split == true { return ("超出范围，已拆分到新钓点", true) }
            if r.moved == true { return ("这个钓点只有这一项素材，钓点位置已一并更新", true) }
            return ("位置已保存", true)
        } catch {
            // 本地已经改好并入队，网络恢复后由 sync 补上
            Task { await SyncService.shared.syncNow(); app.applySyncResult() }
            return ("已保存到本地，联网后自动同步", true)
        }
    }
}

/// 地图页底部就地调整条：素材缩略条 + 恢复/保存。
/// 与详情页的整页版相比更紧凑——它要和地图同屏，不能吃掉半个屏幕。
///
/// 这里**刻意不用 `@Binding`**：面板是靠 `if let adjust` 挂在父视图上的，
/// 退出时 `adjust` 先变 nil、面板还要做 0.2 秒退场动画，
/// 期间任何一次 body 求值去读 `Binding<AdjustSession?>` 的强制解包就会闪退
/// （`Binding($optional)` 的 getter 是 `value!`）。传值 + 闭包回写没有这个问题。
struct MapAdjustPanel: View {
    let session: AdjustSession
    let onPick: (MediaItem) -> Void
    let onRestore: () -> Void
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 7) {
            header
            if session.medias.count > 1 { strip }
            if showsStatus { statusRow }
            actions
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 10)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.16), radius: 12, x: 0, y: 6)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "mappin.and.ellipse")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.primaryDark)
            Text("坐标调整")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Theme.ink)
            Text("· \(session.spot.name)")
                .font(.system(size: 12))
                .foregroundColor(Theme.ink2)
                .lineLimit(1)
            Spacer(minLength: 6)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Theme.ink2)
                    .frame(width: 26, height: 26)
                    .background(Theme.chipBg)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消调整")
        }
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(session.medias.enumerated()), id: \.element.key) { i, m in
                        Button {
                            guard m.key != session.current.key else { return }
                            onPick(m)
                        } label: {
                            ZStack(alignment: .topLeading) {
                                RemoteImage(path: m.thumbPath, localPath: m.localPoster,
                                            rotation: m.rotation, flip: m.flip)
                                    .frame(width: 42, height: 42)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(m.key == session.current.key ? Theme.primary : Color.clear,
                                                          lineWidth: 2)
                                    )

                                Text("\(i + 1)")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 0.5)
                                    .background(Color.black.opacity(0.5))
                                    .clipShape(Capsule())
                                    .padding(2.5)

                                if m.lat == nil {
                                    Image(systemName: "exclamationmark")
                                        .font(.system(size: 7, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 12, height: 12)
                                        .background(Theme.danger)
                                        .clipShape(Circle())
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                        .padding(2.5)
                                }

                                if m.isVideo {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 6.5, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 12, height: 12)
                                        .background(Color.black.opacity(0.5))
                                        .clipShape(Circle())
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                        .padding(2.5)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .id(m.key)
                    }
                }
                .padding(.vertical, 1)
            }
            .onAppear { proxy.scrollTo(session.current.key, anchor: .center) }
            .onChange(of: session.current.key) { _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(session.current.key, anchor: .center) }
            }
        }
        // 横向 ScrollView 在纵向是可伸缩的：面板挂在铺满全屏的 VStack 底部时，
        // 多素材（有素材条）会把整块面板拉到满屏高，缩略图被摊到四角、地图被挤没。
        // 把素材条的高度按「42pt 缩略图 + 上下各 1pt」钉死，面板才保持紧凑。
        .frame(height: 44)
    }

    /// 只在还有话要说时才占一行：多素材的序号、超阈值拆分提醒、无坐标警告
    private var showsStatus: Bool {
        session.medias.count > 1 || session.overflow || session.current.lat == nil
    }

    /// 不再报「距钓点中心多少米」：拖动时数字一直跳，反而是噪声，
    /// 只保留会影响保存结果的那一句（超出阈值会拆成新钓点）
    private var statusText: String {
        var parts: [String] = []
        if session.medias.count > 1 {
            parts.append("第 \(session.index + 1)/\(session.medias.count) 项")
        }
        if session.overflow {
            parts.append("保存后会拆成新钓点")
        }
        return parts.joined(separator: " · ")
    }

    private var statusRow: some View {
        HStack(spacing: 5) {
            if !statusText.isEmpty {
                Image(systemName: session.overflow ? "exclamationmark.triangle.fill" : "location.fill")
                    .font(.system(size: 10.5))
                    .foregroundColor(session.overflow ? Theme.danger : Theme.primary)

                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundColor(session.overflow ? Theme.danger : Theme.ink2)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if session.current.lat == nil {
                Text("原文件无坐标")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.danger)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                onRestore()
            } label: {
                Text("恢复原坐标")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(Theme.chipBg)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)

            Button(action: onSave) {
                HStack(spacing: 5) {
                    if session.saving { ProgressView().tint(.white).scaleEffect(0.7) }
                    Text(session.saving ? "保存中…" : "保存位置")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(Theme.primary)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(session.saving)
        }
    }
}
