import AVFoundation
import AVKit
import ImageIO
import Photos
import SwiftUI
import UIKit

/// 相册详情页的全屏媒体查看器：照片与视频混排，左右滑动切换；
/// 照片单击 / 下滑退出、长按保存到相册；视频滑入自动播放并带进度条，
/// 左上角叉叉或下滑退出全屏。
struct FullscreenMediaViewer: View {
    let medias: [MediaItem]
    @Binding var index: Int

    @Environment(\.dismiss) private var dismiss
    @State private var dragOffset: CGFloat = 0
    @State private var draggingDown = false
    @State private var message: String?
    @State private var messageTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(Array(medias.enumerated()), id: \.element.key) { pair in
                    Group {
                        if pair.element.isVideo {
                            FullscreenVideoPage(media: pair.element,
                                                isActive: pair.offset == index)
                        } else {
                            FullscreenPhotoPage(media: pair.element,
                                                onSingleTap: close,
                                                onMessage: showMessage)
                        }
                    }
                    .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .offset(y: dragOffset)

            VStack(spacing: 0) {
                HStack {
                    Button {
                        close()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭全屏")

                    Spacer()

                    if medias.indices.contains(index) {
                        Text("\(index + 1) / \(medias.count)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                Spacer()
            }
            .opacity(max(0.25, 1 - Double(dragOffset) / 260))

            if let message {
                VStack {
                    Spacer()
                    Text(message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.72))
                        .clipShape(Capsule())
                        .padding(.bottom, 110)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .simultaneousGesture(dismissDrag)
        .onAppear {
            dragOffset = 0
            if medias.isEmpty {
                close()
                return
            }
            index = max(0, min(index, medias.count - 1))
        }
    }

    /// 往下拖退出全屏；只有纵向位移明显大于横向位移时才接管，避免和左右翻页抢手势
    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                let dy = v.translation.height
                let dx = v.translation.width
                if !draggingDown {
                    guard dy > 0, abs(dy) > abs(dx) * 1.25 else { return }
                    draggingDown = true
                }
                dragOffset = max(0, dy)
            }
            .onEnded { v in
                guard draggingDown else { return }
                draggingDown = false
                let shouldClose = dragOffset > 110 || v.predictedEndTranslation.height > 220
                if shouldClose {
                    close()
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                }
            }
    }

    private func close() {
        messageTask?.cancel()
        dismiss()
    }

    private func showMessage(_ text: String) {
        messageTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { message = text }
        let shown = text
        messageTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                if message == shown { message = nil }
            }
        }
    }
}

// MARK: - 本机/远端素材解析

enum FullscreenMediaResolver {
    /// 本机已有的原片：队列里还没上传完的原始素材，或之前落进原图档案的那一份
    static func localOriginalURL(for media: MediaItem) -> URL? {
        if let p = media.localPath, !p.isEmpty,
           FileManager.default.fileExists(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return OriginalStore.fileURL(for: media)
    }

    static func localVideoURL(for media: MediaItem) -> URL? {
        if let orig = localOriginalURL(for: media) { return orig }
        return LocalPreview.videoPreviewURL(mediaUuid: media.uuid ?? "")
    }

    /// 照片全屏展示源：优先本机原图，其次本机封面/压缩版，最后远端兼容版
    static func photoSource(for media: MediaItem) -> (path: String?, localPath: String?) {
        if let orig = localOriginalURL(for: media) {
            return (nil, orig.path)
        }
        if let poster = media.localPoster, !poster.isEmpty,
           FileManager.default.fileExists(atPath: poster) {
            return (nil, poster)
        }
        return (media.viewPath, nil)
    }
}

// MARK: - 照片页

@MainActor
private struct FullscreenPhotoPage: View {
    let media: MediaItem
    let onSingleTap: () -> Void
    let onMessage: (String) -> Void

    @State private var image: UIImage?
    @State private var errorText: String?
    @State private var attempt = 0
    @State private var saving = false

    var body: some View {
        ZStack {
            Color.black

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorText {
                VStack(spacing: 10) {
                    Text(errorText)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button {
                        attempt += 1
                    } label: {
                        Text("点此重试")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            ExclusiveGesture(
                LongPressGesture(minimumDuration: 0.45),
                TapGesture()
            ).onEnded { value in
                switch value {
                case .first:
                    savePhoto()
                case .second:
                    onSingleTap()
                }
            }
        )
        .task(id: "\(media.key)|\(attempt)") {
            await load()
        }
    }

    private func load() async {
        let src = FullscreenMediaResolver.photoSource(for: media)
        let key = "fs-full|\(media.key)|\(src.path ?? "")|\(src.localPath ?? "")"
        if let cached = ImageCache.shared.image(for: key) {
            image = cached
            errorText = nil
            return
        }
        image = nil
        errorText = nil
        do {
            var loaded: UIImage?
            if let local = src.localPath, !local.isEmpty {
                let url = URL(fileURLWithPath: local)
                loaded = await Task.detached(priority: .userInitiated) {
                    Self.decode(fileURL: url)
                }.value
            } else if let path = src.path, !path.isEmpty {
                if let file = LocalPreview.existingPhotoPreview(path: path) {
                    loaded = await Task.detached(priority: .userInitiated) {
                        Self.decode(fileURL: file)
                    }.value
                } else {
                    _ = await APIClient.shared.ensureFreshMediaToken()
                    let data = try await APIClient.shared.mediaData(path: path)
                    LocalPreview.savePhotoPreview(path: path, data: data)
                    loaded = await Task.detached(priority: .userInitiated) {
                        Self.decode(data: data)
                    }.value
                }
            }
            guard !Task.isCancelled else { return }
            if let loaded {
                ImageCache.shared.store(loaded, for: key)
                image = loaded
            } else {
                errorText = "图片加载失败"
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            errorText = "\(error.localizedDescription)\n点此重试"
        }
    }

    nonisolated private static func decode(data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        return decode(src)
    }

    nonisolated private static func decode(fileURL: URL) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return decode(src)
    }

    nonisolated private static func decode(_ src: CGImageSource) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2800,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    private func savePhoto() {
        guard !saving else { return }
        saving = true
        onMessage("正在保存…")
        Task { @MainActor in
            do {
                let data = try await loadSaveData()
                try await PhotoLibrarySaver.save(data: data)
                saving = false
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onMessage("已保存到相册")
            } catch {
                saving = false
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                onMessage("保存失败：\(error.localizedDescription)")
            }
        }
    }

    /// 保存原图优先；没有原图时保存当前展示的兼容版
    private func loadSaveData() async throws -> Data {
        if let orig = FullscreenMediaResolver.localOriginalURL(for: media),
           let data = try? Data(contentsOf: orig), !data.isEmpty {
            return data
        }
        if let poster = media.localPoster, !poster.isEmpty,
           let data = try? Data(contentsOf: URL(fileURLWithPath: poster)), !data.isEmpty {
            return data
        }
        if let path = media.viewPath, !path.isEmpty {
            if let file = LocalPreview.existingPhotoPreview(path: path),
               let data = try? Data(contentsOf: file), !data.isEmpty {
                return data
            }
            _ = await APIClient.shared.ensureFreshMediaToken()
            return try await APIClient.shared.mediaData(path: path)
        }
        throw PhotoLibrarySaver.SaveError.noData
    }
}

private enum PhotoLibrarySaver {
    enum SaveError: LocalizedError {
        case denied
        case noData

        var errorDescription: String? {
            switch self {
            case .denied: return "没有相册写入权限，请在系统设置中允许"
            case .noData: return "这张照片没有可保存的内容"
            }
        }
    }

    static func save(data: Data) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw SaveError.denied
        }
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .photo, data: data, options: nil)
        }
    }
}

// MARK: - 视频页

@MainActor
private final class FullscreenPlayerModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var waiting = false
    @Published var errorText: String?

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var scrubbing = false

    func prepare(media: MediaItem, isActive: Bool) async {
        stop(clearError: true)
        guard isActive else { return }
        waiting = true
        errorText = nil

        if let local = FullscreenMediaResolver.localVideoURL(for: media) {
            start(url: local)
            return
        }

        guard let path = media.viewPath, !path.isEmpty else {
            waiting = false
            errorText = "这个素材没有可播放的视频"
            return
        }

        await APIClient.shared.ensureFreshMediaToken()

        for i in 0..<2 {
            guard !Task.isCancelled else { stop(clearError: false); return }
            guard let url = APIClient.shared.mediaURL(path) else {
                waiting = false
                errorText = "视频地址无效"
                return
            }
            start(url: url)
            if await waitUntilPlaying(seconds: i == 0 ? 10 : 6) {
                waiting = false
                return
            }
            if Task.isCancelled { stop(clearError: false); return }
            stop(clearError: true)
            waiting = true
            if i == 0 {
                await APIClient.shared.refreshMediaToken()
                continue
            }
            waiting = false
            errorText = "视频加载失败，点此重试"
        }
    }

    private func start(url: URL) {
        let p = AVPlayer(url: url)
        player = p

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, let p = self.player else { return }
                if self.duration <= 0, let item = p.currentItem {
                    let d = item.duration.seconds
                    if d.isFinite, d > 0 { self.duration = d }
                }
                guard !self.scrubbing else { return }
                let t = time.seconds
                if t.isFinite {
                    let upper = self.duration > 0 ? self.duration : t
                    self.currentTime = max(0, min(t, upper))
                }
                self.isPlaying = p.timeControlStatus == .playing
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: p.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = false
                if self.duration > 0 { self.currentTime = self.duration }
            }
        }

        timeControlObservation = p.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = status == .playing
                if status == .playing { self.waiting = false }
            }
        }

        statusObservation = p.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let st = item.status
            let d = item.duration.seconds
            let err = item.error
            Task { @MainActor in
                guard let self else { return }
                if d.isFinite, d > 0 { self.duration = d }
                if st == .failed {
                    self.waiting = false
                    if self.errorText == nil { self.errorText = "视频加载失败，点此重试" }
                    if let err { DebugLog.warn("全屏视频播放失败：\(err.localizedDescription)") }
                }
            }
        }

        p.play()
        isPlaying = true
    }

    private func waitUntilPlaying(seconds: Double) async -> Bool {
        guard let p = player else { return false }
        let steps = max(1, Int(seconds / 0.2))
        for _ in 0..<steps {
            if Task.isCancelled { return false }
            if p.timeControlStatus == .playing { return true }
            if let item = p.currentItem, item.status == .failed { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    func togglePlay() {
        guard let p = player else { return }
        if p.timeControlStatus == .playing {
            p.pause()
            isPlaying = false
        } else {
            if duration > 0, currentTime >= duration - 0.15 {
                p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                currentTime = 0
            }
            p.play()
            isPlaying = true
        }
    }

    func beginScrub() {
        scrubbing = true
    }

    func endScrub(to time: Double) {
        scrubbing = false
        let clamped = max(0, min(time, duration > 0 ? duration : time))
        currentTime = clamped
        guard let p = player else { return }
        p.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
               toleranceBefore: .zero,
               toleranceAfter: .zero)
    }

    func stop(clearError: Bool = true) {
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let e = endObserver {
            NotificationCenter.default.removeObserver(e)
        }
        endObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        player?.pause()
        player = nil
        isPlaying = false
        waiting = false
        scrubbing = false
        currentTime = 0
        duration = 0
        if clearError { errorText = nil }
    }
}

@MainActor
private struct FullscreenVideoPage: View {
    let media: MediaItem
    let isActive: Bool

    @StateObject private var model = FullscreenPlayerModel()
    @State private var attempt = 0

    var body: some View {
        ZStack {
            Color.black

            if let player = model.player {
                PlayerLayerView(player: player)
                    .allowsHitTesting(false)
            }

            if let text = model.errorText {
                VStack(spacing: 10) {
                    Text(text)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 30)
                    Button {
                        attempt += 1
                    } label: {
                        Text("点此重试")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(model.player == nil ? 0 : 0.4))
            } else if model.waiting || model.player == nil {
                ProgressView().tint(.white)
            }

            VStack {
                Spacer()
                controls
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(media.key)|\(isActive)|\(attempt)") {
            await model.prepare(media: media, isActive: isActive)
        }
        .onDisappear {
            model.stop()
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                model.togglePlay()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.16))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isPlaying ? "暂停" : "播放")

            Text(timeText(model.currentTime))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.9))
                .monospacedDigit()
                .frame(width: 40, alignment: .trailing)

            Slider(value: $model.currentTime,
                   in: 0...max(model.duration, 0.1),
                   onEditingChanged: { editing in
                       if editing {
                           model.beginScrub()
                       } else {
                           model.endScrub(to: model.currentTime)
                       }
                   })
                .tint(Theme.primary)
                .disabled(model.duration <= 0 || model.player == nil)

            Text(timeText(model.duration))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.9))
                .monospacedDigit()
                .frame(width: 40, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 30)
        .background(
            LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.62)],
                           startPoint: .top, endPoint: .bottom)
        )
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
