import AVKit
import SwiftUI

/// 相册详情（沉浸式）。结构对齐网页 `.overlay`：
/// 顶栏（名称 / 星标 / 更多）→ 主图（可左右滑、左右箭头、索引）→ 缩略图条 → 信息面板（可滚动）。
/// 信息面板里所有可编辑的行都能点：鱼种、备注、名称，素材还能单独改名/星标/删除/微调坐标。
struct SpotDetailView: View {
    let spot: Spot
    let namespace: Namespace.ID

    @EnvironmentObject var app: AppState
    /// 本地刚建的钓点还没有素材，要能看到「还有几项在传」
    @ObservedObject private var uploads = UploadManager.shared

    @State private var index = 0
    @State private var route: EditRoute?
    @State private var confirmDeleteSpot = false
    @State private var pendingDeleteMedia: MediaItem?
    @State private var showMapAppChoice = false

    private var medias: [MediaItem] { spot.items }
    private var current: MediaItem? {
        medias.indices.contains(index) ? medias[index] : nil
    }

    var body: some View {
        ZStack {
            Color(hex: 0x120C06).ignoresSafeArea()

            VStack(spacing: 0) {
                header

                // 空相册也要能改名/加备注/删除：stage 自己会切成空态，只是不显示缩略图条
                stage
                if !medias.isEmpty { strip }
                panel
            }
        }
        .sheet(item: $route) { r in
            sheet(for: r)
        }
        .confirmationDialog("删除后不可恢复，确定删除「\(spot.name)」整个相册？",
                            isPresented: $confirmDeleteSpot,
                            titleVisibility: .visible) {
            Button("删除相册", role: .destructive) {
                Task { await app.deleteSpot(spot) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(deleteMediaTitle, isPresented: Binding(
            get: { pendingDeleteMedia != nil },
            set: { if !$0 { pendingDeleteMedia = nil } }
        ), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let m = pendingDeleteMedia {
                    Task { await deleteMedia(m) }
                }
            }
            Button("取消", role: .cancel) { pendingDeleteMedia = nil }
        }
        .confirmationDialog("用哪个地图导航？", isPresented: $showMapAppChoice, titleVisibility: .visible) {
            ForEach(MapApp.allCases) { a in
                Button(a.title) {
                    if let c = navCoordinate {
                        MapLauncher.navigate(a, lat: c.0, lng: c.1, name: spot.name)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .task {
            // 素材链接靠 mediaToken 签名（有效期 24h）。App 常驻后台超过一天再回来时，
            // 旧签名已过期，所有图片/视频都会 403——打开详情先静默续签。
            await APIClient.shared.ensureFreshMediaToken()
            await app.refreshSpot(spot.id)
            if index >= medias.count { index = 0 }
        }
        .onChange(of: medias.count) { n in
            if index >= n { index = max(0, n - 1) }
        }
    }

    // MARK: - 顶栏

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(spot.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(metaLine)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                Task { await app.toggleStar(spot) }
            } label: {
                Image(systemName: spot.isStarred ? "star.fill" : "star")
                    .font(.system(size: 15))
                    .foregroundColor(spot.isStarred ? Theme.accent : .white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    route = .renameSpot(spot)
                } label: {
                    Label("修改名称", systemImage: "pencil")
                }
                Button {
                    route = .spotSpecies(spot)
                } label: {
                    Label("钓点鱼种", systemImage: "fish")
                }
                Button {
                    route = .spotNote(spot)
                } label: {
                    Label("钓点备注", systemImage: "text.alignleft")
                }
                Button {
                    goToMap()
                } label: {
                    Label("在地图中查看", systemImage: "map")
                }
                if let c = current, c.lat != nil {
                    Button {
                        route = .adjust(spot, c)
                    } label: {
                        Label("微调当前素材位置", systemImage: "scope")
                    }
                }
                Divider()
                Button(role: .destructive) {
                    confirmDeleteSpot = true
                } label: {
                    Label("删除相册", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var metaLine: String {
        let kind = spot.hasVideoFlag ? "含视频" : "照片"
        return "\(spot.count) 项 · \(kind)" + (spot.place.map { " · \($0)" } ?? "")
    }

    // MARK: - 主图

    @ViewBuilder
    private var stage: some View {
        if medias.isEmpty {
            emptyStage
        } else {
            filledStage
        }
    }

    /// 空相册：导入素材时本地就把钓点建好了，照片还在上传队列里
    private var emptyStage: some View {
        ZStack {
            Color.black
            VStack(spacing: 12) {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: 34, weight: .light))
                    .foregroundColor(.white.opacity(0.85))
                Text(waitingCount > 0 ? "还有 \(waitingCount) 项在排队上传" : "这个相册还没有素材")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.92))
                Text(waitingCount > 0
                     ? "这些素材还在上传队列里，传完会自动出现在这里，也可以先到上传页看进度"
                     : "导入照片/视频时，会按素材自带的定位自动建好钓点并归到这里")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.horizontal, 36)
                if waitingCount > 0 {
                    Button {
                        app.showUpload = true
                    } label: {
                        Text("查看上传进度")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 34)
                            .background(Theme.primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
        }
    }

    private var waitingCount: Int { uploads.pendingCount(forSpot: spot.uuid ?? "") }

    private var filledStage: some View {
        ZStack {
            TabView(selection: $index) {
                ForEach(Array(medias.enumerated()), id: \.element.key) { pair in
                    page(pair.element, isFirst: pair.offset == 0)
                        .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            HStack {
                if index > 0 { arrow("chevron.left") { index -= 1 } }
                Spacer()
                if index < medias.count - 1 { arrow("chevron.right") { index += 1 } }
            }
            .padding(.horizontal, 8)

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Text("\(index + 1) / \(medias.count)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.42))
                        .clipShape(Capsule())
                        .padding(.trailing, 10)
                        .padding(.bottom, 8)
                }
            }
        }
    }

    private func arrow(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .background(Color.black.opacity(0.34))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func page(_ media: MediaItem, isFirst: Bool) -> some View {
        ZStack {
            Color.black

            if media.isVideo {
                // 排队中的视频直接播本机原片；上传完成后队列文件已删，自动落到远程地址
                VideoSurface(path: media.viewPath,
                             poster: media.thumbPath,
                             localURL: localFileURL(media),
                             posterLocal: media.localPoster)
            } else if media.viewPath != nil || media.localPoster != nil {
                if isFirst {
                    // 几何动画的源只由相册卡片声明（AlbumView 里那份）。
                    // 详情页这一份必须 isSource: false，否则同一 id 出现两个 source，
                    // SwiftUI 行为未定义，实测表现为详情页图片不渲染。
                    RemoteImage(path: media.viewPath, contentMode: .fit, localPath: media.localPoster)
                        .matchedGeometryEffect(
                            id: "cover-\(spot.key)",
                            in: namespace,
                            isSource: false
                        )
                } else {
                    RemoteImage(path: media.viewPath, contentMode: .fit, localPath: media.localPoster)
                }
            } else {
                missing
            }
        }
        .clipped()
    }

    /// 只在本机文件确实存在时才返回：上传完成后队列会删掉原片，这时得走远程
    private func localFileURL(_ media: MediaItem) -> URL? {
        guard let p = media.localPath, !p.isEmpty,
              FileManager.default.fileExists(atPath: p) else { return nil }
        return URL(fileURLWithPath: p)
    }

    private var missing: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 22))
            Text("素材加载失败")
                .font(.system(size: 12))
        }
        .foregroundColor(.white.opacity(0.5))
    }

    // MARK: - 缩略图条

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(Array(medias.enumerated()), id: \.element.key) { pair in
                        Button {
                            index = pair.offset
                        } label: {
                            RemoteImage(path: pair.element.thumbPath, localPath: pair.element.localPoster)
                                .frame(width: 50, height: 50)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(pair.offset == index ? Theme.primary : Color.clear, lineWidth: 2)
                                )
                                .overlay(alignment: .bottomLeading) {
                                    // 还在排队上传的素材：缩略图上标一个上传箭头
                                    if pair.element.isLocalOnly {
                                        Image(systemName: "arrow.up.circle.fill")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundColor(.white)
                                            .padding(3)
                                    }
                                }
                                .overlay(alignment: .bottomTrailing) {
                                    if pair.element.isVideo {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 7, weight: .bold))
                                            .foregroundColor(.white)
                                            .padding(3)
                                            .background(Color.black.opacity(0.5))
                                            .clipShape(Circle())
                                            .padding(3)
                                    }
                                }
                                .id(pair.offset)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .onChange(of: index) { i in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(i, anchor: .center) }
            }
        }
        .background(Color(hex: 0x1A1108))
    }

    // MARK: - 信息面板

    private var panel: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 10) {
                spotBox
                if let m = current { mediaBox(m) }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 16)
        }
        .frame(maxHeight: 280)
        .background(Color(hex: 0x1A1108))
    }

    private var spotBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("钓点")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.55))
                Spacer()
                if spot.coordinate != nil {
                    smallButton("地图", icon: "map") { goToMap() }
                    smallButton("导航", icon: "location.north.line") { showMapAppChoice = true }
                }
            }

            HStack(spacing: 6) {
                Text(spot.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Button {
                    route = .renameSpot(spot)
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.5))
                }
                .buttonStyle(.plain)
                Spacer()
            }

            editableRow(
                key: "鱼种",
                value: spot.speciesList.isEmpty ? "未填写" : spot.speciesList.joined(separator: "、"),
                empty: spot.speciesList.isEmpty
            ) {
                route = .spotSpecies(spot)
            }

            editableRow(
                key: "备注",
                value: (spot.note?.isEmpty == false) ? spot.note! : "未填写",
                empty: (spot.note ?? "").isEmpty,
                multiline: true
            ) {
                route = .spotNote(spot)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func mediaBox(_ media: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(media.isVideo ? "视频" : "照片")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.55))
                Text("\(index + 1) / \(medias.count)")
                    .font(.system(size: 10.5))
                    .foregroundColor(.white.opacity(0.35))
                Spacer()
                if media.lat != nil {
                    smallButton("导航", icon: "location.north.line") { showMapAppChoice = true }
                }
            }

            HStack(spacing: 6) {
                Text(media.title?.isEmpty == false ? media.title! : "未命名")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                if !media.isLocalOnly {
                    Button {
                        route = .renameMedia(spot, media)
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if media.isLocalOnly {
                    // 服务端还没有这条素材：改名/星标/删除都等它落库之后再给
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.circle")
                            .font(.system(size: 10))
                        Text(media.localNote ?? "待上传")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.primary.opacity(0.9))
                    .clipShape(Capsule())
                } else {
                    Button {
                        Task { await app.toggleMediaStarInPlace(media, in: spot) }
                    } label: {
                        Image(systemName: media.starOn ? "star.fill" : "star")
                            .font(.system(size: 14))
                            .foregroundColor(media.starOn ? Theme.accent : .white.opacity(0.6))
                    }
                    .buttonStyle(.plain)

                    Button {
                        pendingDeleteMedia = media
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 6) {
                Text("拍摄时间")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.45))
                Text(media.shot_at ?? "-")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.8))
                Spacer()
            }

            if media.isLocalOnly {
                VStack(alignment: .leading, spacing: 6) {
                    if let p = media.localProgress, p < 1, (media.localNote ?? "").contains("上传") {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.15))
                                Capsule().fill(Theme.primary.opacity(0.9))
                                    .frame(width: max(2, geo.size.width * min(1, max(0, p))))
                            }
                        }
                        .frame(height: 3)
                    }
                    Text("这条素材还在你手机上，上传完成后会自动出现在其他设备上；现在就能看、能播。")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.45))
                        .lineSpacing(2)
                }
            } else {
                editableRow(
                    key: "鱼种",
                    value: (media.species?.isEmpty == false) ? media.species! : "未填写",
                    empty: (media.species ?? "").isEmpty
                ) {
                    route = .mediaSpecies(spot, media)
                }

                editableRow(
                    key: "备注",
                    value: (media.note?.isEmpty == false) ? media.note! : "未填写",
                    empty: (media.note ?? "").isEmpty,
                    multiline: true
                ) {
                    route = .mediaNote(spot, media)
                }
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func editableRow(key: String, value: String, empty: Bool, multiline: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Text(key)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.45))
                    .frame(width: 42, alignment: .leading)
                Text(value)
                    .font(.system(size: 12.5))
                    .foregroundColor(empty ? .white.opacity(0.35) : .white.opacity(0.9))
                    .lineLimit(multiline ? 3 : 1)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "plus.circle")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.4))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func smallButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9.5))
                Text(title)
                    .font(.system(size: 11))
            }
            .foregroundColor(.white.opacity(0.85))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.12))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 编辑弹层

    @ViewBuilder
    private func sheet(for route: EditRoute) -> some View {
        switch route {
        case .renameSpot(let s):
            RenameSheet(title: "修改钓点名称",
                        hint: "名称会显示在相册封面与地图标记上（1–20 字）",
                        initial: s.name) { name in
                Task { await app.renameSpot(s, to: name) }
            }
        case .renameMedia(let s, let m):
            RenameSheet(title: "修改素材名称",
                        hint: "默认名称取拍摄日期，同日多条自动追加序号（1–20 字）",
                        initial: m.title ?? "") { title in
                Task { await app.renameMedia(m, in: s, to: title) }
            }
        case .spotSpecies(let s):
            SpeciesPicker(title: "钓点鱼种", initial: s.speciesList) { list in
                Task { await app.setSpotSpecies(s, species: list) }
            }
        case .mediaSpecies(let s, let m):
            SpeciesPicker(title: "素材鱼种", initial: splitSpecies(m.species)) { list in
                Task { await app.setMediaSpecies(m, in: s, species: list) }
            }
        case .spotNote(let s):
            NoteEditor(title: (s.note ?? "").isEmpty ? "添加钓点备注" : "修改钓点备注",
                       hint: "记录这处钓点的整体情况：水域类型、常钓时段、停车与到达方式等，最多 200 字",
                       initial: s.note ?? "") { note in
                Task { await app.setSpotNote(s, note: note) }
            }
        case .mediaNote(let s, let m):
            NoteEditor(title: (m.note ?? "").isEmpty ? "添加备注" : "修改备注",
                       hint: "记录当时的钓法、饵料、天气或渔获情况，最多 200 字",
                       initial: m.note ?? "") { note in
                Task { await app.setMediaNote(m, in: s, note: note) }
            }
        case .adjust(let s, let m):
            AdjustPositionView(spot: s, media: m)
        }
    }

    // MARK: - 动作

    private var navCoordinate: (Double, Double)? {
        if let m = current, let la = m.lat, let ln = m.lng, la != 0, ln != 0 {
            return (la, ln)
        }
        return spot.coordinate
    }

    private var deleteMediaTitle: String {
        let kind = pendingDeleteMedia?.isVideo == true ? "条视频" : "张照片"
        return "删除后不可恢复，确定删除这\(kind)？"
    }

    private func deleteMedia(_ media: MediaItem) async {
        let removed = await app.removeMedia(media, from: spot)
        pendingDeleteMedia = nil
        if !removed, index >= medias.count { index = max(0, medias.count - 1) }
    }

    private func goToMap() {
        app.focusSpotID = spot.id
        app.tab = .map
        close()
    }

    private func close() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) {
            app.openedSpot = nil
        }
    }
}

/// 详情页里所有弹层用一种枚举收口，避免五六个 `@State` 布尔的组合爆炸
private enum EditRoute: Identifiable {
    case renameSpot(Spot)
    case renameMedia(Spot, MediaItem)
    case spotSpecies(Spot)
    case mediaSpecies(Spot, MediaItem)
    case spotNote(Spot)
    case mediaNote(Spot, MediaItem)
    case adjust(Spot, MediaItem)

    var id: String {
        switch self {
        case .renameSpot(let s): return "rs-\(s.id)"
        case .renameMedia(let s, let m): return "rm-\(s.id)-\(m.id)"
        case .spotSpecies(let s): return "ss-\(s.id)"
        case .mediaSpecies(let s, let m): return "ms-\(s.id)-\(m.id)"
        case .spotNote(let s): return "sn-\(s.id)"
        case .mediaNote(let s, let m): return "mn-\(s.id)-\(m.id)"
        case .adjust(let s, let m): return "ad-\(s.id)-\(m.id)"
        }
    }
}

/// 鱼种文本拆成数组（服务端用「、」分隔，也兼容逗号/斜杠）
private func splitSpecies(_ text: String?) -> [String] {
    guard let text = text, !text.isEmpty else { return [] }
    let seps = CharacterSet(charactersIn: "、,，/;； \n")
    return text.components(separatedBy: seps).filter { !$0.isEmpty }
}
