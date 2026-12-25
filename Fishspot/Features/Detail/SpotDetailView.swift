import AVKit
import ImageIO
import SwiftUI
import UIKit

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
    /// 全屏媒体查看器（照片单击进入；视频点右上角「全屏」进入）
    @State private var fullscreen = false
    @State private var route: EditRoute?
    @State private var confirmDeleteSpot = false
    @State private var pendingDeleteMedia: MediaItem?
    /// 分享面板：分享 24 小时公开链接（微信 / 钉钉 / QQ 等打开后展示分享页）
    @State private var sharePayload: SharePayload?
    @State private var sharePreparing = false
    /// 「原图」的加载状态：先保留压缩版，按微信的做法在图上转圈报百分比，
    /// 下完再淡入原图；失败时按钮变成「重试」。
    @State private var originalState: OriginalState = .idle
    @State private var originalImage: UIImage?
    /// 按当前素材方向元数据变换后的原图（展示用）
    @State private var originalOrientedImage: UIImage?
    @State private var originalLocalPath: String?
    @State private var originalVideoURL: URL?
    @State private var originalTask: Task<Void, Never>?
    /// 每次点「原图」换一个 token：取消后旧任务即使晚到回调也不会改到新状态
    @State private var originalLoadToken = UUID()
    /// 正在从本机档案读回原图（解码中）：这时不要闪一下「原图」按钮
    @State private var restoringOriginal = false
    /// 当前这份原图属于哪条素材：TabView 换页的那一帧里，旧状态不能被新页误用
    @State private var originalMediaKey: String?
    /// 边缘右滑返回：跟手位移与「是否从边缘起手」的标记
    @State private var edgeDX: CGFloat = 0
    @State private var edgeDragging = false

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
        .sheet(item: $sharePayload) { payload in
            ActivityShareSheet(items: payload.items)
        }
        .fullScreenCover(isPresented: $fullscreen) {
            FullscreenMediaViewer(medias: medias, index: $index) { media, rotation, flip in
                app.setMediaOrientation(media, rotation: rotation, flip: flip)
            }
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
        // 详情是 overlay 而不是 NavigationStack push，没有系统自带的 interactivePopGesture，
        // 这里补一个等效手势：从左边缘起手往右拖，跟手位移，超过阈值松手即退出。
        .offset(x: edgeDX)
        .simultaneousGesture(edgeBackGesture)
        .task {
            // 本机已经有的原图 / 原片（本地导入、或之前点过「原图」）先直接切过去，
            // 不要等网络续签完成才开始读盘。
            restoreOriginalIfAvailable(current)

            // 先把视频兼容版拉到本地（不等网络刷新/续签）：正在播的那条也一起缓存，
            // 下次再进相册就能直接读本地文件。
            prefetchLocalVideos()

            // 素材链接靠 mediaToken 签名（有效期 24h）。App 常驻后台超过一天再回来时，
            // 旧签名已过期，所有图片/视频都会 403——打开详情先静默续签。
            // 非会员纯本地模式没有云端素材，不需要续签也不需要刷新。
            if SyncService.shared.canReadCloud {
                await APIClient.shared.ensureFreshMediaToken()
                await app.refreshSpot(spot.id)
            }
            if index >= medias.count { index = 0 }
            // 同步可能把「本地待上传」换成服务端记录，素材的本地路径会变；
            // 同步完成后再按最新数据决定一次用原图还是压缩版。
            refreshOriginalAfterMediaChange(current)
            prefetchLocalVideos()
        }
        .onChange(of: medias.count) { n in
            if index >= n { index = max(0, n - 1) }
        }
        .onChange(of: index) { _ in
            // 换一条素材：先取消上一条未完成的下载，再判断新这条本机有没有原图。
            // 有就直接用原图（不再是「这一次看」的临时状态）。
            cancelOriginalLoad()
            restoreOriginalIfAvailable(current)
            prefetchLocalVideos()
        }
        .onChange(of: current) { m in
            // 上传完成等同步会原地替换同一条素材（本地路径变成 nil）；
            // 此时若正靠队列里的原片预览，要换成档案里的那一份。
            refreshOriginalAfterMediaChange(m)
            rebuildOriginalOrientedImage()
        }
        .onDisappear {
            cancelOriginalLoad()
        }
    }

    // MARK: - 顶栏

    /// 左边缘右滑退出。限制起手区域（x < 44）并把手势设为同时识别，
    /// 避免和主图左右翻页抢手势。
    private var edgeBackGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                if !edgeDragging, v.startLocation.x < 44, v.translation.width > 0 {
                    edgeDragging = true
                }
                guard edgeDragging else { return }
                edgeDX = max(0, v.translation.width)
            }
            .onEnded { v in
                guard edgeDragging else { return }
                edgeDragging = false
                if v.translation.width > 110 || v.predictedEndTranslation.width > 200 {
                    app.openedSpot = nil
                }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) { edgeDX = 0 }
            }
    }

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
                SpotNameLabel(name: spot.name,
                              isQuerying: app.isNamingSpot(spot),
                              font: .system(size: 15, weight: .semibold),
                              color: .white,
                              statusColor: .white.opacity(0.75),
                              lineLimit: 1)
            }

            Spacer(minLength: 6)

            Button {
                Task { await app.toggleStar(spot) }
            } label: {
                // 这里代表「钓点本身」的星标，用 starOn；
                // isStarred 还包含素材星标，拿它会在钓点未加星时也显示实心星
                Image(systemName: spot.starOn ? "star.fill" : "star")
                    .font(.system(size: 15))
                    .foregroundColor(spot.starOn ? Theme.accent : .white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    guard !sharePreparing else { return }
                    Task { await prepareShare() }
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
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
                     ? "这些素材还在上传队列里，传完会自动出现在这里，也可以先到「我的 → 同步队列」看进度"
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
                    stagePage(pair.element, offset: pair.offset)
                        .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            // 底部只留两样：左边「原图」，右边页码。左右切换靠滑动，不再放箭头
            VStack {
                Spacer()
                HStack(alignment: .center) {
                    originalControl
                    Spacer()
                    Text("\(index + 1) / \(medias.count)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.42))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
        }
    }

    /// 左下角「原图」：本地只有 720p / 1600px 的压缩版，点它才去取原片。
    /// 加载中按微信的习惯显示百分比，并且可以点一下取消；下完只留一个标记。
    @ViewBuilder
    private var originalControl: some View {
        if let m = current {
            // 换页的那一帧里，状态还可能是上一条素材的：
            // key 对不上就按「没有原图状态」处理，避免新页闪出旧图或错误的按钮。
            let state: OriginalState = originalMediaKey == m.key ? originalState : .idle
            switch state {
            case .ready:
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 9.5))
                    Text("原图")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.42))
                .clipShape(Capsule())

            case .loading(let progress):
                Button {
                    cancelOriginalLoad()
                } label: {
                    HStack(spacing: 5) {
                        ProgressView()
                            .scaleEffect(0.5)
                            .tint(.white)
                            .frame(width: 11, height: 11)
                        Text(progress < 0 ? "取消" : "取消 \(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.42))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

            case .failed:
                Button {
                    startOriginalLoad(m)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                        Text("重试原图")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.42))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

            case .idle:
                // 从本机档案读回原图时不要闪一下按钮；读出来就直接是 .ready
                if !restoringOriginal, canShowOriginal(m) {
                    Button {
                        startOriginalLoad(m)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 10))
                            Text("原图")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.42))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// 有没有「更原」的版本可看。
    /// 只在「当前展示的是压缩版」时才算：已经播/看的就是原片时（服务端还没出转码版、
    /// 或素材还在上传队列里），按约定不再给按钮。
    private func canShowOriginal(_ media: MediaItem) -> Bool {
        let hasOriginal = media.storage_key?.isEmpty == false || localFileURL(media) != nil
        guard hasOriginal else { return false }

        if media.isVideo {
            // 有 720p 转码版才谈得上「看原片」；没有就是拿原片在播了
            return media.play_key?.isEmpty == false
        }
        // 照片：服务端有 1920 浏览版 / 640 缩略图，或者本机有 1600 压缩版
        let serverCompressed = media.view_key?.isEmpty == false
            || media.thumb_key?.isEmpty == false
            || media.poster_key?.isEmpty == false
        let localCompressed = media.localPoster?.isEmpty == false && localFileURL(media) != nil
        return serverCompressed || localCompressed
    }

    /// 主图页：照片点一下进入全屏；视频点画面显示控件，「全屏」按钮在控件里一起出现
    @ViewBuilder
    private func stagePage(_ media: MediaItem, offset: Int) -> some View {
        if media.isVideo {
            page(media, isCurrent: offset == index)
        } else {
            page(media, isCurrent: offset == index)
                .contentShape(Rectangle())
                .onTapGesture {
                    index = offset
                    fullscreen = true
                }
        }
    }

    @ViewBuilder
    private func page(_ media: MediaItem, isCurrent: Bool) -> some View {
        ZStack {
            Color.black

            if media.isVideo {
                videoPage(media, isCurrent: isCurrent)
            } else {
                photoPage(media, isCurrent: isCurrent)
            }

            // 微信式原图加载：压缩版不撤走，只在上面压一层进度，
            // 下完再淡入原图，避免中间出现一整块黑屏。
            if isCurrent, originalMediaKey == media.key,
               case .loading(let progress) = originalState {
                originalLoadingOverlay(progress, isVideo: media.isVideo)
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func photoPage(_ media: MediaItem, isCurrent: Bool) -> some View {
        // TabView 会同时建出相邻页：原图状态只属于当前这一条，
        // 不加 isCurrent 的话相邻页会错误地显示当前这张原图。
        if isCurrent, originalMediaKey == media.key, case .ready = originalState {
            if let img = originalOrientedImage ?? originalImage {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .transition(.opacity)
            } else if let local = originalLocalPath {
                // 还在队列里的素材：本机那份就是原片，不走网络
                RemoteImage(path: nil, contentMode: .fit, localPath: local, maxPixel: 2400,
                            rotation: media.rotation, flip: media.flip)
            } else {
                compressedPhoto(media)
            }
        } else {
            compressedPhoto(media)
        }
    }

    @ViewBuilder
    private func compressedPhoto(_ media: MediaItem) -> some View {
        if media.viewPath != nil || media.localPoster != nil || media.localPath != nil {
            // 不要在这一页再声明 matchedGeometryEffect：相册卡片是几何动画的源，
            // 详情页这份一旦挂上，首图会被源卡片的尺寸/位置粘住（实测首图偏移、
            // 被裁掉一截），其它页都正常。整页用 transition(.opacity) 淡入即可。
            RemoteImage(path: media.viewPath, contentMode: .fit, localPath: media.localPoster,
                        rotation: media.rotation, flip: media.flip)
        } else {
            missing
        }
    }

    @ViewBuilder
    private func videoPage(_ media: MediaItem, isCurrent: Bool) -> some View {
        if isCurrent, originalMediaKey == media.key,
           case .ready = originalState, let url = originalVideoURL {
            VideoSurface(path: nil,
                         poster: media.thumbPath,
                         localURL: url,
                         posterLocal: media.localPoster,
                         isActive: isCurrent && !fullscreen,
                         onFullscreen: { fullscreen = true })
        } else if isCurrent, originalMediaKey == media.key, case .loading = originalState {
            // 原片下载期间先停在封面上，不要把压缩版视频继续播下去
            if media.thumbPath != nil || media.localPoster != nil {
                RemoteImage(path: media.thumbPath, contentMode: .fit,
                            localPath: media.localPoster,
                            rotation: media.rotation, flip: media.flip)
            } else {
                Color.black
            }
        } else {
            VideoSurface(path: media.viewPath,
                         poster: media.thumbPath,
                         localURL: videoLocalURL(media),
                         posterLocal: media.localPoster,
                         isActive: isCurrent && !fullscreen,
                         onFullscreen: { fullscreen = true })
        }
    }

    private func originalLoadingOverlay(_ progress: Double, isVideo: Bool) -> some View {
        ZStack {
            Color.black.opacity(0.3)
            VStack(spacing: 9) {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.25), lineWidth: 3)
                    if progress < 0 {
                        ProgressView().tint(.white)
                    } else {
                        Circle()
                            .trim(from: 0, to: max(0.02, min(1, progress)))
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }
                .frame(width: 52, height: 52)

                Text(isVideo ? "正在加载原片" : "正在加载原图")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 原图加载

    /// 本机有原片就直接用；否则按 storage_key 去服务器取。
    /// 照片与视频走同一套状态机，进度里显示字节百分比。
    private func startOriginalLoad(_ media: MediaItem) {
        cancelOriginalLoad()
        originalMediaKey = media.key

        // 还在队列里的素材，localPath 就是原片，不需要下载
        if let local = localFileURL(media) {
            if media.isVideo {
                originalVideoURL = local
            } else {
                originalLocalPath = local.path
            }
            originalState = .ready
            return
        }

        guard let key = media.storage_key, !key.isEmpty else {
            originalState = .failed("没有可加载的原图")
            return
        }

        let title = (media.title?.isEmpty == false ? media.title! : (media.isVideo ? "视频" : "照片"))
        let detail = media.isVideo ? "原片" : "原图"
        let job = TransferCenter.shared.begin(title: title, detail: detail)
        let mediaKey = media.key
        let token = UUID()
        originalLoadToken = token
        originalState = .loading(-1)

        originalTask = Task { @MainActor in
            do {
                if media.isVideo {
                    let tmp = try await APIClient.shared.mediaDownload(path: key) { p in
                        Task { @MainActor in
                            updateOriginalProgress(p, mediaKey: mediaKey, token: token, job: job)
                        }
                    }
                    try Task.checkCancellation()
                    guard token == originalLoadToken, current?.key == mediaKey else {
                        try? FileManager.default.removeItem(at: tmp)
                        TransferCenter.shared.cancel(job)
                        return
                    }
                    // 搬进原片档案：既能让后续预览直接复用，也给临时文件补上扩展名。
                    // AVPlayer 对无扩展名的临时文件经常认不出容器，表现就是「下完了不能播」。
                    let installed = OriginalStore.installVideo(
                        tempURL: tmp,
                        mediaUuid: media.uuid,
                        storageKey: media.storage_key
                    )
                    if let installed {
                        originalVideoURL = installed
                        originalState = .ready
                        TransferCenter.shared.finish(job)
                    } else {
                        try? FileManager.default.removeItem(at: tmp)
                        originalState = .failed("原片保存失败，请重试")
                        TransferCenter.shared.finish(job, error: "原片保存失败")
                    }
                } else {
                    let data = try await APIClient.shared.mediaData(path: key) { p in
                        Task { @MainActor in
                            updateOriginalProgress(p, mediaKey: mediaKey, token: token, job: job)
                        }
                    }
                    try Task.checkCancellation()
                    guard token == originalLoadToken, current?.key == mediaKey else {
                        TransferCenter.shared.cancel(job)
                        return
                    }
                    // 先落盘再解码：只要用户成功看过一次原图，
                    // 之后换页、重进详情都直接读本机，不会再出现「原图」按钮。
                    _ = OriginalStore.saveImage(data: data,
                                                 mediaUuid: media.uuid,
                                                 storageKey: media.storage_key)
                    let img = Self.decodeOriginal(data)
                    if img == nil {
                        OriginalStore.remove(for: media)
                    }
                    withAnimation(.easeOut(duration: 0.2)) {
                        originalImage = img
                        rebuildOriginalOrientedImage()
                        originalState = img == nil ? .failed("原图解析失败") : .ready
                    }
                    TransferCenter.shared.finish(job, error: img == nil ? "原图解析失败" : nil)
                }
            } catch is CancellationError {
                TransferCenter.shared.cancel(job)
            } catch {
                guard token == originalLoadToken, current?.key == mediaKey else {
                    TransferCenter.shared.cancel(job)
                    return
                }
                DebugLog.warn("原图/原片加载失败 key=\(media.key) err=\(error.localizedDescription)")
                originalState = .failed(error.localizedDescription)
                TransferCenter.shared.finish(job, error: error.localizedDescription)
            }
        }
    }

    /// 本机已经有原图 / 原片就自动切过去：
    /// 1. 队列里还没传完的素材——导入时 App 里存的就是原图；
    /// 2. `OriginalStore` 里已经落盘的（之前点过「原图」，或本地导入上传完成后归档的）。
    /// 都没有才保持压缩版，等用户自己点「原图」。
    private func restoreOriginalIfAvailable(_ media: MediaItem?) {
        guard let media, !restoringOriginal else { return }
        if case .loading = originalState, originalMediaKey == media.key { return }
        originalMediaKey = media.key

        if let local = localFileURL(media) {
            if media.isVideo {
                originalVideoURL = local
            } else {
                originalLocalPath = local.path
            }
            originalState = .ready
            return
        }

        guard let key = OriginalStore.cacheKey(mediaUuid: media.uuid,
                                               storageKey: media.storage_key),
              let file = OriginalStore.fileURL(cacheKey: key) else { return }

        if media.isVideo {
            originalVideoURL = file
            originalState = .ready
            return
        }

        restoringOriginal = true
        let token = originalLoadToken
        Task { @MainActor in
            let img = await Task.detached(priority: .userInitiated) {
                Self.decodeOriginal(fileURL: file)
            }.value
            // 只认 token：切页 / 退出会 cancel 并换 token；同一条素材被同步替换
            // （id-0 → uuid）时位置没变，读出来的原图仍然该显示。
            guard token == originalLoadToken else { return }
            restoringOriginal = false
            if let img {
                withAnimation(.easeOut(duration: 0.15)) {
                    originalImage = img
                    rebuildOriginalOrientedImage()
                    originalState = .ready
                }
            } else {
                // 档案坏了：删掉并退回压缩版，让用户还能重新点「原图」
                OriginalStore.remove(cacheKey: key)
                originalState = .idle
            }
        }
    }

    /// 同一条素材的内容被同步更新后，重新确认原图来源是否还在。
    /// 典型场景：上传完成时队列把原片移进档案，`localPath` 变成 nil。
    private func rebuildOriginalOrientedImage() {
        guard let raw = originalImage else { originalOrientedImage = nil; return }
        guard let media = current else { originalOrientedImage = raw; return }
        let r = media.effectiveRotation
        let f = media.effectiveFlip ? 1 : 0
        originalOrientedImage = MediaTransform.isIdentity(rotation: r, flip: f)
            ? raw
            : MediaTransform.apply(raw, rotation: r, flip: f)
    }

    private func refreshOriginalAfterMediaChange(_ media: MediaItem?) {
        guard let media else { return }
        if case .loading = originalState, originalMediaKey == media.key { return }
        if originalMediaKey != media.key {
            cancelOriginalLoad()
            restoreOriginalIfAvailable(media)
            return
        }

        switch originalState {
        case .ready:
            // 照片已经解码在内存里就不用管；视频 / 本地路径要看文件还在不在
            if originalImage != nil { return }
            var missing = false
            if let p = originalLocalPath,
               !FileManager.default.fileExists(atPath: p) { missing = true }
            if let u = originalVideoURL,
               !FileManager.default.fileExists(atPath: u.path) { missing = true }
            if !missing { return }
            cancelOriginalLoad()
            restoreOriginalIfAvailable(media)
        case .idle, .failed:
            restoreOriginalIfAvailable(media)
        case .loading:
            break
        }
    }

    private func updateOriginalProgress(_ progress: Double, mediaKey: String,
                                        token: UUID, job: UUID) {
        guard token == originalLoadToken, current?.key == mediaKey,
              case .loading = originalState else { return }
        originalState = .loading(progress)
        TransferCenter.shared.update(job, progress: progress)
    }

    /// 退出详情 / 切到下一条：取消下载。
    /// 已经落进 `OriginalStore` 的原片不删——那是用户加载过、之后要复用的原图。
    private func cancelOriginalLoad() {
        originalLoadToken = UUID()
        originalTask?.cancel()
        originalTask = nil
        if let url = originalVideoURL,
           url.path.hasPrefix(FileManager.default.temporaryDirectory.path) {
            try? FileManager.default.removeItem(at: url)
        }
        originalVideoURL = nil
        originalImage = nil
        originalOrientedImage = nil
        originalLocalPath = nil
        originalState = .idle
        originalMediaKey = nil
        restoringOriginal = false
    }

    /// 原图解码上限 2400px：既保留屏幕上看得出的细节，
    /// 又不至于把一张 50MP 的照片整张摊进内存。
    private static func decodeOriginal(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeOriginal(src)
    }

    private static func decodeOriginal(fileURL: URL) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return decodeOriginal(src)
    }

    private static func decodeOriginal(_ src: CGImageSource) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    /// 视频播放用的本机文件：压缩版（720p）优先；还没上传完就用队列里的原片
    private func videoLocalURL(_ media: MediaItem) -> URL? {
        if let preview = LocalPreview.videoPreviewURL(mediaUuid: media.uuid ?? "") {
            return preview
        }
        return localFileURL(media)
    }

    /// 进详情页就把这一处的视频 720p 拉到本地（正在看的那条排最前：
    /// 边播边下，下完就留在本机，下次进入不用再等缓冲）
    private func prefetchLocalVideos() {
        var jobs = medias.filter { $0.isVideo }
            .map { (uuid: $0.uuid ?? "", path: $0.viewPath,
                    title: $0.title?.isEmpty == false ? $0.title! : "视频") }
        guard !jobs.isEmpty else { return }
        if let cur = current?.uuid,
           let i = jobs.firstIndex(where: { $0.uuid == cur }), i > 0 {
            let job = jobs.remove(at: i)
            jobs.insert(job, at: 0)
        }
        Task.detached(priority: .utility) {
            await LocalPreview.prefetchVideos(jobs)
        }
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
                            RemoteImage(path: pair.element.thumbPath, localPath: pair.element.localPoster,
                                        rotation: pair.element.rotation, flip: pair.element.flip)
                                .frame(width: 50, height: 50)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(pair.offset == index ? Theme.primary : Color.clear, lineWidth: 2)
                                )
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
                if let c = spot.coordinate {
                    smallButton("地图", icon: "map") { goToMap() }
                    MapAppChoiceButton(lat: c.0, lng: c.1, name: spot.name) {
                        smallButtonLabel("导航", icon: "location.north.line")
                    }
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
                value: SpeciesRules.line(spot.speciesList),
                empty: spot.speciesList.isEmpty
            ) {
                route = .spotSpecies(spot)
            }

            editableRow(
                key: "备注",
                value: spot.note ?? "",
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
                if media.lat != nil, let c = navCoordinate {
                    MapAppChoiceButton(lat: c.0, lng: c.1, name: spot.name) {
                        smallButtonLabel("导航", icon: "location.north.line")
                    }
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

                // 卡片上不显示上传状态：进度只在「上传」页看，素材卡片保持干净
                if !media.isLocalOnly {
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

            // 还没落库的素材：不显示上传进度，也不给编辑（改了服务端也没这条记录）
            if !media.isLocalOnly {
                editableRow(
                    key: "鱼种",
                    value: media.species.map { SpeciesRules.line(SpeciesRules.split($0)) } ?? "",
                    empty: (media.species ?? "").isEmpty
                ) {
                    route = .mediaSpecies(spot, media)
                }

                editableRow(
                    key: "备注",
                    value: media.note ?? "",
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
                // 没填就什么都不写：不摆「未填写」这种占位字，留白反而更清楚
                if !empty {
                    Text(value)
                        .font(.system(size: 12.5))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(multiline ? 3 : 1)
                        .multilineTextAlignment(.leading)
                }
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
            smallButtonLabel(title, icon: icon)
        }
        .buttonStyle(.plain)
    }

    private func smallButtonLabel(_ title: String, icon: String) -> some View {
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
                        hint: "名称默认取素材的原始文件名，可改成更好记的名字（1–20 字）",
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
            AdjustPositionView(spot: s, media: m, medias: s.items)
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
        // 用 key 而不是 id：本地新建的钓点 id 都是 0
        app.focusSpotKey = spot.key
        app.tab = .map
        close()
    }

    // MARK: - 分享钓点

    /// 直接生成 24 小时有效的公开分享链接，立即交给系统分享面板；
    /// 素材的兼容格式转换与上传在后台异步完成，会员云端素材直接引用。
    @MainActor
    private func prepareShare() async {
        guard !sharePreparing else { return }
        sharePreparing = true
        defer { sharePreparing = false }

        do {
            let url = try await ShareManager.shared.createShare(
                spot: spot,
                isMember: MembershipStore.shared.isMember || MembershipStore.shared.isExpiredMember)
            sharePayload = SharePayload(items: [url])
        } catch {
            app.showToast(error.localizedDescription)
        }
    }

    private func close() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) {
            app.openedSpot = nil
        }
    }
}

/// 「原图」的加载状态。`loading` 里的 Double 是 0…1 的进度，-1 表示总大小未知。
private enum OriginalState: Equatable {
    case idle
    case loading(Double)
    case ready
    case failed(String)
}

/// 分享面板载荷（公开链接 URL）：`[Any]` 不满足 Identifiable，这里包一层让 `.sheet(item:)` 每次都能重新弹出
private struct SharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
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
        case .renameSpot(let s): return "rs-\(s.key)"
        case .renameMedia(let s, let m): return "rm-\(s.key)-\(m.key)"
        case .spotSpecies(let s): return "ss-\(s.key)"
        case .mediaSpecies(let s, let m): return "ms-\(s.key)-\(m.key)"
        case .spotNote(let s): return "sn-\(s.key)"
        case .mediaNote(let s, let m): return "mn-\(s.key)-\(m.key)"
        case .adjust(let s, let m): return "ad-\(s.key)-\(m.key)"
        }
    }
}

/// 鱼种文本拆成数组（规则见 `SpeciesRules`：顿号/逗号/分号/斜杠/空白都算分隔，
/// 拆出来的每个名字都不带标点）
private func splitSpecies(_ text: String?) -> [String] {
    SpeciesRules.split(text)
}
