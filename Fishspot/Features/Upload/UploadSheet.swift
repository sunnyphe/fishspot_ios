import PhotosUI
import SwiftUI

/// 上传页。
///
/// 这个视图只是 `UploadManager` 的一层皮：任务、进度、断点全部由管理器持有，
/// 所以「关闭弹窗」「切到相册页」「App 被划掉再打开」都不影响上传，
/// 未完成的任务下次启动会自己接着传。
@MainActor
struct UploadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var mgr = UploadManager.shared

    @State private var selection: [PhotosPickerItem] = []
    @State private var species = ""
    @State private var note = ""
    @State private var importing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fields
                    picker
                    if importing { importingHint }
                    if !mgr.tasks.isEmpty { list }
                    summary
                    actions
                    hint
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("上传鱼获")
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

    private var importingHint: some View {
        HStack(spacing: 8) {
            ProgressView().scaleEffect(0.7)
            Text("正在把素材复制到本机队列，稍后自动开始上传")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2)
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(mgr.tasks) { task in
                UploadRow(task: task) { mgr.cancel(task.id) }
                if task.id != mgr.tasks.last?.id {
                    Divider().overlay(Theme.line)
                }
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private var summary: some View {
        if !mgr.tasks.isEmpty {
            HStack(spacing: 6) {
                if mgr.running {
                    ProgressView().scaleEffect(0.6)
                    Text("正在上传 · 未完成 \(mgr.pendingCount) 项 · \(Int(mgr.overallProgress * 100))%")
                } else if mgr.pendingCount > 0 {
                    Image(systemName: "pause.circle")
                    Text("\(mgr.pendingCount) 项未完成，等待续传")
                } else {
                    Image(systemName: "checkmark.circle")
                    Text(doneSummary)
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 12))
            .foregroundColor(Theme.ink2)
        }
    }

    private var doneSummary: String {
        let ok = mgr.tasks.filter { $0.status == .ok }.count
        let dup = mgr.tasks.filter { $0.status == .duplicate }.count
        let fail = mgr.tasks.filter { $0.status == .failed }.count
        var text = "成功 \(ok) 项"
        if dup > 0 { text += "，重复跳过 \(dup) 项" }
        if fail > 0 { text += "，失败 \(fail) 项" }
        return text
    }

    @ViewBuilder
    private var actions: some View {
        if mgr.pendingCount > 0 && !mgr.running {
            Button {
                mgr.retryAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                    Text("继续上传（\(mgr.pendingCount) 项）")
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Theme.primary)
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }

        if mgr.finishedCount > 0 && !mgr.running {
            Button {
                mgr.clearFinished()
            } label: {
                Text("清除已完成记录（\(mgr.finishedCount) 项）")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.ink2)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Theme.line, lineWidth: 1)
                    )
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
        let existedUuids = Set(app.spots.compactMap { $0.uuid })
        // 去重：本次选择里重复的、以及队列中还没传完的同一条，直接跳过。
        // 用「大小 + 原始文件名」当指纹——同一张照片重复选中时这两项必然相同，
        // 不同照片撞上的概率极低，且不需要为每条素材先算一遍全文件哈希。
        var seenSigs = Set(UploadManager.shared.tasks.filter { !$0.status.isFinished }
            .map { "\($0.size)-\($0.displayName)" })
        var duplicates = 0
        var batch: [PickedMedia] = []
        var noGps = 0
        for item in picked {
            let label = "\(mgr.tasks.count + batch.count + 1)"
            guard var media = await MediaImporter.load(item, displayName: "素材 \(label)") else { continue }
            let sig = "\(media.size)-\(media.displayName)"
            if seenSigs.contains(sig) {
                duplicates += 1
                // 临时副本没用了，删掉免得白占几百 MB
                try? FileManager.default.removeItem(at: media.url)
                continue
            }
            seenSigs.insert(sig)
            // 导入即建点：读素材自带 GPS，按服务端同一套规则匹配已有钓点，没有就地新建。
            // 这一步不等上传完成，所以相册里立刻就能看到这个钓点；
            // 新建时名字取地名（区+街道），与服务端入库时同一个来源（/api/geo/reverse）。
            if let tag = await GeoReader.read(media.url, isVideo: media.isVideo) {
                media.shotAt = tag.shotAt
                media.spotUuid = await SyncService.shared.resolveSpot(
                    lat: tag.lat, lng: tag.lng, shotAt: tag.shotAt)
            } else {
                noGps += 1
            }
            batch.append(media)
        }
        guard !batch.isEmpty else {
            app.showToast(duplicates > 0
                          ? "这 \(duplicates) 项之前导入过，已跳过"
                          : "没能读取到这些素材，请重试")
            return
        }
        mgr.enqueue(batch, species: species.trimmingCharacters(in: .whitespaces),
                    note: note.trimmingCharacters(in: .whitespaces))
        app.applySyncResult()
        // 本次导入新建了哪些钓点：置顶 + 打「新建」角标，并优先用它做提示
        let created = app.spots.filter { s in
            guard let u = s.uuid else { return false }
            return !existedUuids.contains(u)
        }
        for s in created { app.markFreshSpot(s.key) }
        if noGps > 0 {
            app.showToast("\(batch.count - noGps) 项已归入钓点；\(noGps) 项没有定位信息，服务端会拒收")
        } else if batch.count == 1, let uuid = batch[0].spotUuid,
                  let spot = app.spots.first(where: { $0.uuid == uuid }) {
            app.showToast(created.contains(where: { $0.uuid == uuid })
                          ? "已新建钓点「\(spot.name)」"
                          : "已归入「\(spot.name)」")
        } else {
            app.showToast("已归入 \(Set(batch.compactMap { $0.spotUuid }).count) 个钓点，开始上传")
        }
        if duplicates > 0 {
            app.showToast("已跳过 \(duplicates) 项重复素材")
        }
        species = ""
        note = ""
    }
}

/// 单条任务行：状态图标 + 进度条 + 原因
private struct UploadRow: View {
    let task: UploadTask
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.14))
                    .frame(width: 26, height: 26)
                icon
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.displayName)
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.ink)
                        .lineLimit(1)
                    Text(sizeText)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ink2)
                    Spacer(minLength: 2)
                    Text(task.statusText)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(tint)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.line.opacity(0.7))
                        Capsule()
                            .fill(tint.opacity(0.75))
                            .frame(width: max(0, geo.size.width * ratio))
                    }
                }
                .frame(height: 3)

                if !task.message.isEmpty {
                    Text(task.message)
                        .font(.system(size: 10.5))
                        .foregroundColor(tint)
                        .lineLimit(2)
                }
                if !task.spotName.isEmpty {
                    Text("已归入「\(task.spotName)」")
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ok)
                        .lineLimit(1)
                }
            }

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.ink2.opacity(0.6))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var ratio: Double {
        if task.status.isFinished { return 1 }
        if task.status == .queued { return 0 }
        return max(0.02, min(1, task.progress))
    }

    private var tint: Color {
        switch task.status {
        case .queued: return Theme.ink2
        case .uploading, .processing: return Theme.primary
        case .waiting: return Color(hex: 0xB8781F)
        case .ok: return Theme.ok
        case .duplicate: return Color(hex: 0x8A6414)
        case .failed: return Theme.danger
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch task.status {
        case .queued:
            Image(systemName: "clock").font(.system(size: 11))
        case .uploading, .processing:
            ProgressView().scaleEffect(0.55)
        case .waiting:
            Image(systemName: "pause").font(.system(size: 10, weight: .bold))
        case .ok:
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
        case .duplicate:
            Image(systemName: "equal").font(.system(size: 11, weight: .bold))
        case .failed:
            Image(systemName: "exclamationmark").font(.system(size: 11, weight: .bold))
        }
    }

    private var sizeText: String {
        if task.size >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(task.size) / 1024 / 1024)
        }
        return String(format: "%.0f KB", Double(task.size) / 1024)
    }
}
