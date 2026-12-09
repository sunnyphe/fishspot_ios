import Photos
import PhotosUI
import SwiftUI

/// 导入页。
///
/// 这一页只做一件事：把相册里选中的素材读出来、认出坐标、归到钓点。
/// 真正的字节传输交给 `UploadManager` 在后台跑，进度到「我的 → 导入队列」看。
/// 之所以这么分：用户勾完照片最关心的是「它认得准不准、归到哪个相册」，
/// 而不是某一条传了百分之几——把字节百分比摆在最显眼的位置只会制造焦虑。
@MainActor
struct UploadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var mgr = UploadManager.shared

    @State private var selection: [PhotosPickerItem] = []
    @State private var species = ""
    @State private var note = ""
    @State private var importing = false
    /// 本次导入的清单：只反映「读坐标 → 归类到钓点」，处理完就自动消失
    @State private var rows: [ImportRow] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fields
                    picker
                    if !rows.isEmpty { importList }
                    queueHint
                    hint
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
        .onChange(of: selection) { newValue in
            Task { await importSelection(newValue) }
        }
        .onAppear {
            // 还有没传完的（比如刚才在后台被系统掐断），打开页面就接着传
            if !mgr.pending.isEmpty { mgr.retryAll() }
        }
    }

    // MARK: - 上半部分

    private var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("先填鱼种/备注，再选素材（随任务一起保存）")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2)
            TextField("鱼种（可选，如：鲫鱼）", text: $species)
                .fsField()
            TextField("备注（可选，如：连发四口）", text: $note)
                .fsField()
        }
    }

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
        .disabled(importing)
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
                Text("\(mgr.pendingCount) 项正在后台上传，进度见「我的 → 导入队列」")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2)
                Spacer(minLength: 0)
            }
        }
    }

    private var hint: some View {
        Text("选完素材就按它自带的定位在本地建好钓点：名字取地名（区+街道，与服务端同一套规则），同一处会归入同一个相册。素材立刻出现在相册里，点进去就能看照片、播视频，这时它们还在排队上传。\n关掉这个页面、退到后台、甚至退出 App 都不会丢任务：素材已复制到本机队列，下次打开自动从断点续传。没有定位信息的素材服务端不收，请先在相机里开启定位。")
            .font(.system(size: 11.5))
            .foregroundColor(Theme.ink2)
            .lineSpacing(3)
    }

    // MARK: - 动作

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

        let existedUuids = Set(app.spots.compactMap { $0.uuid })
        // 去重：本次选择里重复的、以及队列中还没传完的同一条，直接跳过。
        // 用「大小 + 原始文件名」当指纹——同一张照片重复选中时这两项必然相同，
        // 不同照片撞上的概率极低，且不需要为每条素材先算一遍全文件哈希。
        var seenSigs = Set(mgr.tasks.filter { !$0.status.isFinished }
            .map { "\($0.size)-\($0.displayName)" })
        var batch: [PickedMedia] = []
        var rowSpot: [UUID: String?] = [:]
        var duplicates = 0
        var noGps = 0

        for (index, item) in picked.enumerated() {
            let rid = rowIds[index]
            update(rid) { $0.stage = .reading }

            guard var media = await MediaImporter.load(item, fallbackName: "素材 \(index + 1)") else {
                update(rid) { $0.name = "第 \(index + 1) 项"; $0.stage = .failed("读不出来，原片可能还在 iCloud") }
                continue
            }
            let shownName = media.displayName
            update(rid) { $0.name = shownName }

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
            guard let tag = await GeoReader.read(media.url, isVideo: media.isVideo) else {
                noGps += 1
                update(rid) { $0.stage = .failed("没有定位信息，服务端不收") }
                continue
            }
            media.shotAt = tag.shotAt
            media.spotUuid = await SyncService.shared.resolveSpot(
                lat: tag.lat, lng: tag.lng, shotAt: tag.shotAt)
            batch.append(media)
            rowSpot[rid] = media.spotUuid
        }

        guard !batch.isEmpty else {
            if duplicates > 0 {
                app.showToast("这 \(duplicates) 项之前导入过，已跳过")
            } else {
                app.showToast("这些素材没能导入，原因见清单")
            }
            return
        }

        mgr.enqueue(batch, species: species.trimmingCharacters(in: .whitespaces),
                    note: note.trimmingCharacters(in: .whitespaces))
        app.applySyncResult()
        // 本次导入新建了哪些钓点：置顶 + 打「新建」角标
        let created = app.spots.filter { s in
            guard let u = s.uuid else { return false }
            return !existedUuids.contains(u)
        }
        for s in created { app.markFreshSpot(s.key) }

        // 归类完成。钓点名字要等上面 applySyncResult 之后才查得到，所以放到这里统一回填
        var finished: [UUID] = []
        for (rid, uuid) in rowSpot {
            let name = uuid.flatMap { u in app.spots.first(where: { $0.uuid == u })?.name } ?? ""
            update(rid) { $0.stage = .done(name.isEmpty ? "已加入导入队列" : "已归入「\(name)」") }
            finished.append(rid)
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
        if noGps > 0 { tip += "；\(noGps) 项没有定位信息" }
        if duplicates > 0 { tip += "；跳过 \(duplicates) 项重复" }
        app.showToast(tip)

        species = ""
        note = ""

        // 处理完的行自动消失，清单退回空白（失败项留着，好让用户看清原因）
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            rows.removeAll { finished.contains($0.id) }
        }
    }

    private func ensurePhotoAccess() async {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    private func update(_ id: UUID, _ body: (inout ImportRow) -> Void) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        body(&rows[i])
    }
}

/// 清单里的一行
struct ImportRow: Identifiable {
    enum Stage: Equatable {
        case waiting            // 已列入，还没轮到
        case reading            // 读文件与坐标
        case locating           // 按坐标归类到钓点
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
        case .done(let t): return t
        case .failed(let t): return t
        }
    }

    private var tint: Color {
        switch row.stage {
        case .waiting: return Theme.ink2
        case .reading, .locating: return Theme.primary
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
        case .done:
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundColor(tint)
        case .failed:
            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundColor(tint)
        }
    }
}
