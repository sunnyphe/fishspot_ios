import Photos
import SwiftUI
import UIKit
import HXPhotoPicker

/// HXPhotoPicker 的勾选闸门：App 里已经存在的系统相册资源直接在网格里置灰、
/// 不能勾选，也不能被滑动多选带上。
private final class ExistingAssetGate: NSObject, PhotoPickerControllerDelegate {
    private let index: ExistingMediaIndex

    init(index: ExistingMediaIndex) {
        self.index = index
    }

    func pickerController(
        _ pickerController: PhotoPickerController,
        canSelectAsset photoAsset: PhotoAsset
    ) -> Bool {
        guard let id = photoAsset.phAsset?.localIdentifier else { return true }
        return !index.isExisting(assetId: id)
    }
}

/// 导入页：使用 HXPhotoPicker 的标准相册选择器（网格、滑动多选、预览、iCloud 加载与
/// 权限引导），App 里已有的素材按唯一编号识别后置灰不可再次选中；选完后读取坐标、
/// 归到钓点，交给 UploadManager 处理。
@MainActor
struct UploadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var mgr = UploadManager.shared

    @State private var importing = false
    @State private var showResult = false
    /// 本次导入的清单：只反映「读坐标 → 归类到钓点」，处理完就自动消失
    @State private var rows: [ImportRow] = []

    /// 读取完、等用户决定的那批素材（有坐标 / 没坐标各一堆）
    @State private var pendingWithGps: [PendingItem] = []
    @State private var pendingNoGps: [PendingItem] = []
    @State private var pendingDuplicates = 0
    /// 非 nil 表示正在问「要不要导入无坐标素材」
    @State private var prompt: ImportPrompt?
    @State private var gate: ExistingAssetGate?
    @State private var didPresent = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if showResult && prompt == nil {
                resultOverlay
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
                .zIndex(10)
            }
        }
        .onAppear { presentPicker() }
    }

    // MARK: - 标准相册选择器

    private func presentPicker() {
        guard !didPresent else { return }
        didPresent = true
        // 还有没传完的（比如刚才在后台被系统掐断），打开页面就接着传
        if !mgr.pending.isEmpty { mgr.retryAll() }

        let index = ExistingMediaIndex(spots: app.spots, tasks: mgr.tasks)
        let gate = ExistingAssetGate(index: index)
        self.gate = gate

        var config = PickerConfiguration()
        config.languageType = .simplifiedChinese
        config.appearanceStyle = .normal
        config.modalPresentationStyle = .fullScreen
        config.albumShowMode = .popup
        config.selectMode = .multiple
        config.maximumSelectedCount = 0
        config.maximumSelectedPhotoCount = 0
        config.maximumSelectedVideoCount = 0
        config.isSelectedOriginal = true
        config.isDisableLivePhoto = true
        config.photoList.allowAddCamera = false
        config.photoList.allowSwipeToSelect = true
        config.photoList.rowNumber = 4
        config.photoList.isShowAssetNumber = true
        config.photoList.cell.selectBox.style = .number
        config.photoList.cell.selectBox.size = CGSize(width: 23, height: 23)
        config.photoList.bottomView.isHiddenOriginalButton = true
        config.photoList.bottomView.isHiddenEditButton = true
        config.previewView.bottomView.isHiddenOriginalButton = true
        config.previewView.bottomView.isHiddenEditButton = true
        config.photoList.backgroundColor = .white
        config.themeColor = UIColor(Theme.primary)
        config.shouldAutorotate = false
        config.supportedInterfaceOrientations = .portrait

        Photo.picker(
            config,
            sender: topViewController(),
            delegate: gate,
            finish: { result, _ in
                handlePickerFinished(result)
            },
            cancel: { _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    dismiss()
                }
            }
        )
    }

    private func handlePickerFinished(_ result: PickerResult) {
        let assets = result.photoAssets.compactMap { $0.phAsset }
        guard !assets.isEmpty else {
            dismiss()
            return
        }
        Task { @MainActor in
            await importSelectedAssets(assets)
        }
    }

    private func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    // MARK: - 处理结果

    private var resultOverlay: some View {
        ZStack {
            Color.black.opacity(0.36).ignoresSafeArea()
            VStack(spacing: 12) {
                if rows.isEmpty {
                    ProgressView()
                        .scaleEffect(1.05)
                    Text("正在读取素材…")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.ink2)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(rows) { row in
                                ImportRowView(row: row)
                                if row.id != rows.last?.id {
                                    Divider().overlay(Theme.line)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                }

                if !importing {
                    Button {
                        dismiss()
                    } label: {
                        Text("完成")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(Theme.ink)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .frame(maxWidth: 320)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: Color.black.opacity(0.16), radius: 22, y: 10)
            .padding(.horizontal, 26)
        }
    }

    // MARK: - 读取

    private func importSelectedAssets(_ assets: [PHAsset]) async {
        guard !assets.isEmpty else { return }

        importing = true
        showResult = true
        rows = assets.map { _ in ImportRow(name: "读取中…") }

        let existingIndex = ExistingMediaIndex(spots: app.spots, tasks: mgr.tasks)
        let libraryNames = Set(app.spots.flatMap { $0.items }.compactMap { $0.title }
            .map { MediaImporter.plainName($0) })
        var seenNames = libraryNames
        var seenSigs = Set(mgr.tasks.filter { !$0.status.isFinished }
            .map { "\($0.size)-\($0.displayName)" })
        var withGps: [PendingItem] = []
        var noGps: [PendingItem] = []
        var duplicates = 0

        for (index, asset) in assets.enumerated() {
            let rid = rows[index].id
            if existingIndex.isExisting(assetId: asset.localIdentifier) {
                duplicates += 1
                update(rid) { $0.name = "已有素材"; $0.stage = .failed("之前导入过，已跳过") }
                continue
            }
            update(rid) { $0.stage = .reading }

            let resolved = await MediaImporter.originalFilename(of: asset)
            if let nm = resolved {
                let key = MediaImporter.plainName(nm)
                if seenNames.contains(key) {
                    duplicates += 1
                    update(rid) { $0.name = nm; $0.stage = .failed("之前导入过，已跳过") }
                    continue
                }
                seenNames.insert(key)
            }

            guard var media = await MediaImporter.load(asset: asset,
                                                       fallbackName: "素材 \(index + 1)") else {
                update(rid) { $0.name = "第 \(index + 1) 项"; $0.stage = .failed("读不出来，原片可能还在 iCloud") }
                continue
            }
            media.ensureMediaUuid()
            update(rid) { $0.name = media.displayName }

            let sig = "\(media.size)-\(media.displayName)"
            if seenSigs.contains(sig) {
                duplicates += 1
                try? FileManager.default.removeItem(at: media.url)
                update(rid) { $0.stage = .failed("之前导入过，已跳过") }
                continue
            }
            seenSigs.insert(sig)

            update(rid) { $0.stage = .locating }
            var tag = await GeoReader.read(media.url, isVideo: media.isVideo)
            if tag == nil, let la = media.lat, let ln = media.lng {
                tag = GeoTag(lat: la, lng: ln, shotAt: media.shotAt ?? asset.creationDate)
            }
            if let tag {
                media.lat = tag.lat
                media.lng = tag.lng
                if let s = tag.shotAt { media.shotAt = s }
                // 这里只匹配已经存在的钓点，不新建。新建放到用户确认导入之后，
                // 避免导入到一半取消/崩溃时留下一堆没有素材的空钓点。
                media.spotUuid = SyncService.shared.matchSpot(
                    lat: tag.lat, lng: tag.lng)?.uuid
                withGps.append(PendingItem(row: rid, media: media))
            } else {
                media.noGps = true
                noGps.append(PendingItem(row: rid, media: media))
                update(rid) { $0.stage = .asking }
            }
        }

        importing = false
        pendingDuplicates = duplicates
        if noGps.isEmpty {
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
            showResult = true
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
        let localOnly = !SyncService.shared.canBackupToCloud
        var batch: [PickedMedia] = []
        for item in withGps {
            var m = item.media
            m.ensureMediaUuid()
            if m.spotUuid == nil, let lat = m.lat, let lng = m.lng {
                m.spotUuid = SyncService.shared.resolveSpotSync(
                    lat: lat, lng: lng, shotAt: m.shotAt)
            }
            if let aid = m.sourceAssetId, let mu = m.mediaUuid {
                AssetIdentityStore.shared.register(assetId: aid, mediaUuid: mu)
            }
            batch.append(m)
        }
        if !noGps.isEmpty {
            let uuid = SyncService.shared.ensureNoGpsSpot()
            for item in noGps {
                var m = item.media
                m.spotUuid = uuid
                m.noGps = true
                m.ensureMediaUuid()
                if let aid = m.sourceAssetId, let mu = m.mediaUuid {
                    AssetIdentityStore.shared.register(assetId: aid, mediaUuid: mu)
                }
                batch.append(m)
            }
        }

        guard !batch.isEmpty else {
            showResult = true
            app.showToast(pendingDuplicates > 0
                          ? "这 \(pendingDuplicates) 项之前导入过，已跳过"
                          : "这些素材没能导入，原因见清单")
            return
        }

        if localOnly {
            // 非会员纯本地模式：不显示上传队列文案
            for item in withGps + noGps {
                update(item.row) { $0.stage = .done("已保存到本机") }
            }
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
        if !localOnly {
            for item in withGps + noGps {
                let target = item.media.spotUuid
                let name = target.flatMap { u in app.spots.first(where: { $0.uuid == u })?.name }
                    ?? (item.media.noGps ? SpotRules.noGpsName : "")
                update(item.row) { $0.stage = .done(name.isEmpty ? "已加入同步队列" : "已归入「\(name)」") }
            }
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
        if localOnly { tip = "已保存 \(batch.count) 项到本机" }
        if !noGps.isEmpty { tip += "；\(noGps.count) 项没有定位信息" }
        if pendingDuplicates > 0 { tip += "；跳过 \(pendingDuplicates) 项重复" }
        app.showToast(tip)

        // 导入完成就收掉选择面板，回到相册
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            dismiss()
        }
    }

    /// 放弃一批已读出来的素材：临时副本删掉，清单上留个结果
    private func abandon(_ items: [PendingItem], reason: String) {
        for item in items {
            try? FileManager.default.removeItem(at: item.media.url)
            update(item.row) { $0.stage = .failed(reason) }
        }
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
