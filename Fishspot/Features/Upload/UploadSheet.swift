import Photos
import PhotosUI
import SwiftUI

/// 导入页。
///
/// 这一页只做一件事：把相册里选中的素材读出来、认出坐标、归到钓点。
/// 真正的字节传输交给 `UploadManager` 在后台跑，进度到「我的 → 同步队列」看。
/// 之所以这么分：用户勾完照片最关心的是「它认得准不准、归到哪个相册」，
/// 而不是某一条传了百分之几——把字节百分比摆在最显眼的位置只会制造焦虑。
@MainActor
struct UploadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var mgr = UploadManager.shared

    @State private var selection: [PhotosPickerItem] = []
    @State private var importing = false
    /// 本次导入的清单：只反映「读坐标 → 归类到钓点」，处理完就自动消失
    @State private var rows: [ImportRow] = []

    /// 读取完、等用户决定的那批素材（有坐标 / 没坐标各一堆）
    @State private var pendingWithGps: [PendingItem] = []
    @State private var pendingNoGps: [PendingItem] = []
    @State private var pendingDuplicates = 0
    /// 非 nil 表示正在问「要不要导入无坐标素材」
    @State private var prompt: ImportPrompt?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    picker
                    if !rows.isEmpty { importList }
                    queueHint
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("导入素材")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                        .foregroundColor(Theme.primary)
                }
            }
        }
        .overlay {
            if let prompt {
                ImportPromptCard(
                    prompt: prompt,
                    onClose: { resolve(.cancel) },
                    onSecondary: { resolve(prompt == .allNoGps ? .cancel : .importWithGpsOnly) },
                    onPrimary: { resolve(.importAll) }
                )
            }
        }
        .onChange(of: selection) { newValue in
            Task { await importSelection(newValue) }
        }
        .onAppear {
            // 还有没传完的（比如刚才在后台被系统掐断），打开页面就接着传
            if !mgr.pending.isEmpty { mgr.retryAll() }
        }
    }

    // MARK: - 上半部分

    private var picker: some View {
        PhotosPicker(
            selection: $selection,
            maxSelectionCount: 20,
            matching: .any(of: [.images, .videos]),
            photoLibrary: .shared()
        ) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 16))
                Text(importing ? "正在读取素材…" : "选择照片或视频")
                    .font(.system(size: 14, weight: .medium))
            }
            .foregroundColor(Theme.primaryDark)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Theme.chipBg)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        }
        .disabled(importing || prompt != nil)
    }

    /// 选完立刻出现的清单：一行一条，只讲「坐标认没认出、归到了哪个钓点」
    private var importList: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                ImportRowView(row: row)
                if row.id != rows.last?.id {
                    Divider().overlay(Theme.line)
                }
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private var queueHint: some View {
        if mgr.pendingCount > 0 {
            HStack(spacing: 7) {
                ProgressView().scaleEffect(0.65)
                Text("\(mgr.pendingCount) 项正在后台上传，进度见「我的 → 同步队列」")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2)
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 读取

    private func importSelection(_ picked: [PhotosPickerItem]) async {
        guard !picked.isEmpty else { return }
        importing = true
        defer {
            importing = false
            selection = []
        }

        // 读原始文件名要查相册；没授权时会拿不到，静默请求一次，拒绝就用「素材 N」兜底
        await ensurePhotoAccess()

        // 先把整批列进清单，勾完立刻能看到有哪几条、每条卡在哪一步
        var rowIds: [UUID] = []
        for _ in picked {
            let row = ImportRow(name: "读取中…")
            rows.append(row)
            rowIds.append(row.id)
        }

        // 去重（导入的第一道关）：先只查相册里的原始文件名，不落文件、不读坐标、不建点。
        // 库里已有的同名素材、队列里还没传完的、本批里重复勾选的，全在这里判掉——
        // 重复项连 iCloud 原片都不用下载。
        let libraryNames = Set(app.spots.flatMap { $0.items }.compactMap { $0.title }
            .map { Self.plainName($0) })
        var seenNames = libraryNames
        var seenSigs = Set(mgr.tasks.filter { !$0.status.isFinished }
            .map { "\($0.size)-\($0.displayName)" })
        var withGps: [PendingItem] = []
        var noGps: [PendingItem] = []
        var duplicates = 0

        for (index, item) in picked.enumerated() {
            let rid = rowIds[index]
            update(rid) { $0.stage = .reading }

            // 原始文件名只读相册元数据，不碰文件本体，所以能放在最前面
            let resolved = await MediaImporter.originalFilename(of: item)
            if let nm = resolved {
                let key = Self.plainName(nm)
                if seenNames.contains(key) {
                    duplicates += 1
                    update(rid) { $0.name = nm; $0.stage = .failed("之前导入过，已跳过") }
                    continue
                }
                seenNames.insert(key)
            }

            guard var media = await MediaImporter.load(item, fallbackName: "素材 \(index + 1)",
                                                       resolvedName: resolved) else {
                update(rid) { $0.name = "第 \(index + 1) 项"; $0.stage = .failed("读不出来，原片可能还在 iCloud") }
                continue
            }
            update(rid) { $0.name = media.displayName }

            // 第二道：没授权相册时拿不到文件名，只能退回「大小 + 文件名」这个指纹，
            // 顺便挡住同一条素材被系统拆成两个 item 交上来的情况
            let sig = "\(media.size)-\(media.displayName)"
            if seenSigs.contains(sig) {
                duplicates += 1
                // 临时副本没用了，删掉免得白占几百 MB
                try? FileManager.default.removeItem(at: media.url)
                update(rid) { $0.stage = .failed("之前导入过，已跳过") }
                continue
            }
            seenSigs.insert(sig)

            update(rid) { $0.stage = .locating }
            // 导入即建点：读素材自带 GPS，按服务端同一套规则匹配已有钓点，没有就地新建。
            // 这一步不等上传完成，所以相册里立刻就能看到这个钓点。
            if let tag = await GeoReader.read(media.url, isVideo: media.isVideo) {
                media.shotAt = tag.shotAt
                media.spotUuid = await SyncService.shared.resolveSpot(
                    lat: tag.lat, lng: tag.lng, shotAt: tag.shotAt)
                withGps.append(PendingItem(row: rid, media: media))
            } else {
                // 读不出坐标：先别入队，等用户在弹窗里决定（见 resolve）
                media.noGps = true
                noGps.append(PendingItem(row: rid, media: media))
                update(rid) { $0.stage = .asking }
            }
        }

        pendingDuplicates = duplicates
        if noGps.isEmpty {
            // 全部都有坐标：正常导入
            commit(withGps: withGps, noGps: [])
        } else {
            pendingWithGps = withGps
            pendingNoGps = noGps
            prompt = withGps.isEmpty ? .allNoGps : .partial
        }
    }

    // MARK: - 用户决定之后

    private func resolve(_ choice: Decision) {
        let withGps = pendingWithGps
        let noGps = pendingNoGps
        pendingWithGps = []
        pendingNoGps = []
        prompt = nil

        switch choice {
        case .cancel:
            // 叉叉＝放弃导入：勾选的所有素材都不导入（两种提示框口径一致）
            abandon(withGps + noGps, reason: "已取消导入")
        case .importWithGpsOnly:
            commit(withGps: withGps, noGps: [])
            abandon(noGps, reason: "没有定位信息，未导入")
        case .importAll:
            commit(withGps: withGps, noGps: noGps)
        }
    }

    /// 入队。`noGps` 非空时先把「无定位照片/视频」这个相册准备好，再一并入队。
    private func commit(withGps: [PendingItem], noGps: [PendingItem]) {
        let existedUuids = Set(app.spots.compactMap { $0.uuid })
        var batch = withGps.map(\.media)
        if !noGps.isEmpty {
            let uuid = SyncService.shared.ensureNoGpsSpot()
            for item in noGps {
                var m = item.media
                m.spotUuid = uuid
                m.noGps = true
                batch.append(m)
            }
        }

        guard !batch.isEmpty else {
            app.showToast(pendingDuplicates > 0
                          ? "这 \(pendingDuplicates) 项之前导入过，已跳过"
                          : "这些素材没能导入，原因见清单")
            return
        }

        mgr.enqueue(batch, species: "", note: "")
        app.applySyncResult()

        // 本次导入新建了哪些钓点：置顶 + 打「新建」角标。无定位相册不参与置顶。
        let created = app.spots.filter { s in
            guard let u = s.uuid else { return false }
            return !existedUuids.contains(u) && !s.isNoGps
        }
        for s in created { app.markFreshSpot(s.key) }

        // 素材落进「已经存在」的相册时也要置顶，展示效果等同于新建；
        // 但它确实不是新建的，所以不打「新建」角标
        let createdUuids = Set(created.compactMap { $0.uuid })
        for uuid in Set(batch.compactMap { $0.spotUuid }) where !createdUuids.contains(uuid) {
            if let s = app.spots.first(where: { $0.uuid == uuid }), !s.isNoGps {
                app.markBumpedSpot(s.key)
            }
        }

        // 归类完成。钓点名字要等上面 applySyncResult 之后才查得到，所以放到这里统一回填
        var finished: [UUID] = []
        for item in withGps + noGps {
            let target = item.media.spotUuid
            let name = target.flatMap { u in app.spots.first(where: { $0.uuid == u })?.name }
                ?? (item.media.noGps ? SpotRules.noGpsName : "")
            update(item.row) { $0.stage = .done(name.isEmpty ? "已加入同步队列" : "已归入「\(name)」") }
            finished.append(item.row)
        }

        var tip: String
        if batch.count == 1, let uuid = batch[0].spotUuid,
           let spot = app.spots.first(where: { $0.uuid == uuid }) {
            tip = created.contains(where: { $0.uuid == uuid })
                ? "已新建钓点「\(spot.name)」"
                : "已归入「\(spot.name)」"
        } else {
            tip = "已导入 \(batch.count) 项，归入 \(Set(batch.compactMap { $0.spotUuid }).count) 个钓点"
        }
        if !noGps.isEmpty { tip += "；\(noGps.count) 项没有定位信息" }
        if pendingDuplicates > 0 { tip += "；跳过 \(pendingDuplicates) 项重复" }
        app.showToast(tip)

        // 处理完的行自动消失，清单退回空白（失败项留着，好让用户看清原因）
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            rows.removeAll { finished.contains($0.id) }
        }
    }

    /// 放弃一批已读出来的素材：临时副本删掉，清单上留个结果
    private func abandon(_ items: [PendingItem], reason: String) {
        for item in items {
            try? FileManager.default.removeItem(at: item.media.url)
            update(item.row) { $0.stage = .failed(reason) }
        }
    }

    private func ensurePhotoAccess() async {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// 去重用的名字：去掉扩展名、统一小写。
    /// 服务端存标题时也剥掉了扩展名（`IMG_4521.MOV` → `IMG_4521`），两边才对得上。
    private static func plainName(_ name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let dot = n.lastIndex(of: "."),
              n.distance(from: dot, to: n.endIndex) <= 5 else { return n }
        return String(n[..<dot])
    }

    private func update(_ id: UUID, _ body: (inout ImportRow) -> Void) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        body(&rows[i])
    }
}

/// 一条「已读出、还没决定去留」的素材：清单行 id + 临时文件
private struct PendingItem {
    let row: UUID
    let media: PickedMedia
}

/// 问用户要不要收无坐标素材
private enum ImportPrompt {
    case allNoGps   // 一条坐标都没有
    case partial    // 一部分没有

    var title: String {
        switch self {
        case .allNoGps: return "选择的素材无坐标信息，导入后不能生成钓点，将放入「无定位照片/视频」"
        case .partial: return "部分素材无坐标信息，导入后不能自动生成钓点"
        }
    }

    var secondary: String {
        switch self {
        case .allNoGps: return "放弃导入"
        case .partial: return "只导入带坐标素材"
        }
    }

    var primary: String {
        switch self {
        case .allNoGps: return "依旧导入"
        case .partial: return "全部导入"
        }
    }
}

private enum Decision {
    case cancel
    case importWithGpsOnly
    case importAll
}

/// 确认弹窗：右上角叉叉＝放弃导入（全部不导入），两个按钮给出另一种选择。
///
/// 没用系统 alert 是因为它没有右上角的叉叉，而用户明确要求「叉叉等同于放弃导入」。
private struct ImportPromptCard: View {
    let prompt: ImportPrompt
    let onClose: () -> Void
    let onSecondary: () -> Void
    let onPrimary: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.36).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 10) {
                    Text(prompt.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(Theme.ink)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.ink2)
                            .frame(width: 26, height: 26)
                            .background(Theme.bg)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("放弃导入")
                }

                HStack(spacing: 10) {
                    // 左侧是推荐选项（放弃导入 / 只导入带坐标素材）：深色实心、白字，
                    // 视觉上当作默认动作。右侧那个「依旧导入 / 全部导入」故意做成浅色，
                    // 不抢注意力，避免用户顺手把无坐标素材也倒进来。
                    Button(action: onSecondary) {
                        Text(prompt.secondary)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(Theme.ink)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button(action: onPrimary) {
                        Text(prompt.primary)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Theme.ink2)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(Theme.chipBg)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(Theme.line, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(18)
            .frame(maxWidth: 330)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: Color.black.opacity(0.16), radius: 22, y: 10)
            .padding(.horizontal, 26)
        }
    }
}

/// 清单里的一行
struct ImportRow: Identifiable {
    enum Stage: Equatable {
        case waiting            // 已列入，还没轮到
        case reading            // 读文件与坐标
        case locating           // 按坐标归类到钓点
        case asking             // 没有坐标，等用户确认
        case done(String)       // 归好了
        case failed(String)     // 这条没进来，带原因
    }

    let id = UUID()
    var name: String
    var stage: Stage = .waiting
}

private struct ImportRowView: View {
    let row: ImportRow

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.14))
                    .frame(width: 26, height: 26)
                icon
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(row.name)
                    .font(.system(size: 13))
                    .foregroundColor(Theme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(stageText)
                    .font(.system(size: 11.5))
                    .foregroundColor(tint)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var stageText: String {
        switch row.stage {
        case .waiting: return "排队中"
        case .reading: return "识别坐标…"
        case .locating: return "归类到钓点…"
        case .asking: return "没有定位信息，等待确认"
        case .done(let t): return t
        case .failed(let t): return t
        }
    }

    private var tint: Color {
        switch row.stage {
        case .waiting: return Theme.ink2
        case .reading, .locating: return Theme.primary
        case .asking: return Theme.primaryDark
        case .done: return Theme.ok
        case .failed: return Theme.danger
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch row.stage {
        case .waiting:
            Image(systemName: "clock").font(.system(size: 11)).foregroundColor(tint)
        case .reading, .locating:
            ProgressView().scaleEffect(0.55)
        case .asking:
            Image(systemName: "questionmark").font(.system(size: 11, weight: .bold)).foregroundColor(tint)
        case .done:
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundColor(tint)
        case .failed:
            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundColor(tint)
        }
    }
}
