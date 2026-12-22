import AVFoundation
import AVKit
import ImageIO
import Photos
import SwiftUI
import UIKit

/// 相册详情页的全屏媒体查看器：照片与视频混排，左右滑动切换；
/// 照片单击 / 下滑退出、长按保存到相册；视频滑入自动播放并带进度条，
/// 左上角叉叉或下滑退出全屏。
private struct PhotoEditSession: Identifiable {
    let id = UUID()
    let mediaKey: String
    let image: UIImage
    let rotation: Int
    let flip: Int
}

struct FullscreenMediaViewer: View {
    let medias: [MediaItem]
    @Binding var index: Int
    /// 照片旋转/翻转确认后回调（仅修改显示方向元数据，不同步写相册）
    let onOrientationChange: (MediaItem, Int, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var dragOffset: CGFloat = 0
    @State private var draggingDown = false
    @State private var message: String?
    @State private var messageTask: Task<Void, Never>?
    /// 正在旋转编辑的照片（覆盖在整个查看器上方，隐藏关闭按钮/页码并禁止翻页）
    @State private var editingSession: PhotoEditSession?
    /// 本次查看期间已确认的方向元数据（优先于传入的 media 快照）
    @State private var orientationOverrides: [String: (rotation: Int, flip: Int)] = [:]
    /// 当前照片被放大时，禁掉下滑退出全屏，交给图片自己平移
    @State private var photoZoomed = false

    private var pageSelection: Binding<Int> {
        Binding(get: { index }, set: { next in
            if editingSession == nil { index = next }
        })
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: pageSelection) {
                ForEach(Array(medias.enumerated()), id: \.element.key) { pair in
                    Group {
                        if pair.element.isVideo {
                            FullscreenVideoPage(media: pair.element,
                                                isActive: pair.offset == index)
                        } else {
                            let orientation = orientation(for: pair.element)
                            FullscreenPhotoPage(
                                media: pair.element,
                                rotation: orientation.rotation,
                                flip: orientation.flip,
                                isPageActive: pair.offset == index,
                                onSingleTap: close,
                                onMessage: showMessage,
                                onBeginEdit: { img, r, f in
                                    editingSession = PhotoEditSession(mediaKey: pair.element.key,
                                                                      image: img,
                                                                      rotation: r,
                                                                      flip: f)
                                },
                                onZoomChanged: { z in
                                    if pair.offset == index { photoZoomed = z }
                                }
                            )
                        }
                    }
                    .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .offset(y: dragOffset)
            .allowsHitTesting(editingSession == nil)

            // 顶部关闭/页码：编辑照片时让位给编辑器的「旋转 / 左右翻转 / ✓」
            if editingSession == nil {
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
            }

            if let session = editingSession {
                FullscreenPhotoEditor(baseImage: session.image,
                                      initialRotation: session.rotation,
                                      initialFlip: session.flip) { rotation, flip in
                    editingSession = nil
                    guard let media = medias.first(where: { $0.key == session.mediaKey }) else { return }
                    let previous = orientation(for: media)
                    guard rotation != previous.rotation || flip != previous.flip else { return }
                    orientationOverrides[session.mediaKey] = (rotation: rotation, flip: flip)
                    onOrientationChange(media, rotation, flip)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    showMessage("已应用旋转")
                }
                .transition(.opacity)
                .zIndex(20)
            }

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
                .zIndex(30)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .simultaneousGesture(dismissDrag)
        .onChange(of: index) { _ in
            photoZoomed = false
        }
        .onAppear {
            dragOffset = 0
            if medias.isEmpty {
                close()
                return
            }
            index = max(0, min(index, medias.count - 1))
        }
        .onDisappear {
            FullscreenAudio.deactivate()
        }
    }

    /// 往下拖退出全屏；只有纵向位移明显大于横向位移时才接管，避免和左右翻页抢手势
    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                guard editingSession == nil, !photoZoomed else { return }
                let dy = v.translation.height
                let dx = v.translation.width
                if !draggingDown {
                    guard dy > 0, abs(dy) > abs(dx) * 1.25 else { return }
                    draggingDown = true
                }
                dragOffset = max(0, dy)
            }
            .onEnded { v in
                guard draggingDown, editingSession == nil, !photoZoomed else { return }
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

    private func orientation(for media: MediaItem) -> (rotation: Int, flip: Int) {
        if let o = orientationOverrides[media.key] { return o }
        return (media.effectiveRotation, media.effectiveFlip ? 1 : 0)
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
    enum PhotoSource: Equatable {
        /// 本机原片（队列里的原始文件，或之前存进原图档案的那一份）
        case localOriginal(URL)
        /// 本机兼容版（本地缓存的预览图/封面）
        case localCompatible(URL)
        /// 远端兼容版（/uploads 的 view 图）
        case remoteCompatible(String)

        var cacheKey: String {
            switch self {
            case .localOriginal(let u): return "orig|\(u.path)"
            case .localCompatible(let u): return "local|\(u.path)"
            case .remoteCompatible(let p): return "remote|\(p)"
            }
        }
    }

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

    /// 照片全屏展示源：优先本机原图，其次本机兼容版，最后远端兼容版。
    /// 返回具体来源，保存时按「当前展示的是什么就保存什么」取字节。
    static func photoSource(for media: MediaItem) -> PhotoSource? {
        if let orig = localOriginalURL(for: media) {
            return .localOriginal(orig)
        }
        if let poster = media.localPoster, !poster.isEmpty,
           FileManager.default.fileExists(atPath: poster) {
            return .localCompatible(URL(fileURLWithPath: poster))
        }
        if let view = media.viewPath, !view.isEmpty {
            return .remoteCompatible(view)
        }
        return nil
    }
}

// MARK: - 照片页

@MainActor
private struct FullscreenPhotoPage: View {
    let media: MediaItem
    let rotation: Int
    let flip: Int
    let isPageActive: Bool
    let onSingleTap: () -> Void
    let onMessage: (String) -> Void
    let onBeginEdit: (UIImage, Int, Int) -> Void
    let onZoomChanged: (Bool) -> Void

    @State private var image: UIImage?
    @State private var source: FullscreenMediaResolver.PhotoSource?
    @State private var errorText: String?
    @State private var attempt = 0
    @State private var saving = false
    @State private var showMenu = false
    @State private var preparingEdit = false

    // 缩放/平移
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var containerSize: CGSize = .zero

    private var displayImage: UIImage? { image }
    private var rotationTurns: Int { MediaTransform.normalize(rotation) }
    private var isFlipped: Bool { flip != 0 }
    private var orientationTag: String { "\(rotationTurns)-\(isFlipped ? 1 : 0)" }
    private var isZoomed: Bool { scale > 1.01 }
    /// 旋转 90°/270° 时显示宽高对调，用对调后的画框承载再旋转，保证缩放/适配后的画面仍完整贴合屏幕
    private var swapsAxes: Bool { rotationTurns % 2 == 1 }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let img = displayImage {
                    // 旋转/翻转直接用视图变换渲染：方向属性变化时画面立即跟着变，
                    // 不再依赖状态回调里重新生成位图（之前确认后要退出重进才生效）
                    Image(uiImage: img)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: swapsAxes ? geo.size.height : geo.size.width,
                               height: swapsAxes ? geo.size.width : geo.size.height)
                        .rotationEffect(.degrees(Double(rotationTurns) * 90))
                        .scaleEffect(x: isFlipped ? -1 : 1, y: 1)
                        .scaleEffect(scale)
                        .offset(offset)
                        .animation(.interactiveSpring(response: 0.22, dampingFraction: 0.9), value: scale)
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

                if preparingEdit {
                    ProgressView().tint(.white)
                        .padding(14)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Circle())
                }

                if showMenu { menuOverlay }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onAppear { containerSize = geo.size }
            .onChange(of: geo.size) { containerSize = $0 }
            .gesture(
                ExclusiveGesture(
                    LongPressGesture(minimumDuration: 0.45),
                    TapGesture()
                ).onEnded { value in
                    switch value {
                    case .first:
                        guard !showMenu, !preparingEdit else { return }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        showMenu = true
                    case .second:
                        if showMenu {
                            showMenu = false
                        } else if isZoomed {
                            resetZoom(animated: true)
                        } else {
                            onSingleTap()
                        }
                    }
                }
            )
            .highPriorityGesture(panGesture, including: (isZoomed && !showMenu) ? .all : .none)
            .simultaneousGesture(zoomGesture, including: showMenu ? .none : .all)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(media.key)|\(attempt)") {
            await load()
        }
        .onChange(of: orientationTag) { _ in
            resetZoom(animated: false)
        }
        .onChange(of: scale) { s in
            if isPageActive { onZoomChanged(s > 1.01) }
        }
        .onDisappear {
            if isPageActive { onZoomChanged(false) }
        }
    }

    // MARK: 长按菜单

    private var menuOverlay: some View {
        ZStack {
            Color.black.opacity(0.35)
                .contentShape(Rectangle())
                .onTapGesture { showMenu = false }

            VStack(spacing: 0) {
                menuRow(title: "保存", icon: "square.and.arrow.down") {
                    showMenu = false
                    savePhoto()
                }
                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 0.6)
                    .padding(.horizontal, 16)
                menuRow(title: "旋转", icon: "rotate.right") {
                    showMenu = false
                    startEditing()
                }
            }
            .frame(width: 190)
            .background(Color(white: 0.17))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: Color.black.opacity(0.45), radius: 18, y: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
        .zIndex(5)
    }

    private func menuRow(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 缩放与平移

    private var zoomGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let next = min(max(1, lastScale * value), 5)
                scale = next
            }
            .onEnded { _ in
                if scale < 1.03 {
                    resetZoom(animated: true)
                } else {
                    clampOffset()
                    lastScale = scale
                    lastOffset = offset
                    if isPageActive { onZoomChanged(true) }
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                guard isZoomed, !showMenu else { return }
                offset = CGSize(width: lastOffset.width + v.translation.width,
                                height: lastOffset.height + v.translation.height)
                clampOffset()
            }
            .onEnded { _ in
                guard isZoomed else { return }
                clampOffset()
                lastOffset = offset
            }
    }

    private func clampOffset() {
        let baseSize = displayImage?.size ?? .zero
        let imgSize = swapsAxes
            ? CGSize(width: baseSize.height, height: baseSize.width)
            : baseSize
        guard imgSize.width > 1, imgSize.height > 1,
              containerSize.width > 1, containerSize.height > 1 else {
            offset = .zero
            return
        }
        let fit = min(containerSize.width / imgSize.width, containerSize.height / imgSize.height)
        let shownW = imgSize.width * fit
        let shownH = imgSize.height * fit
        let maxX = max(0, (shownW * scale - containerSize.width) / 2)
        let maxY = max(0, (shownH * scale - containerSize.height) / 2)
        offset.width = min(max(offset.width, -maxX), maxX)
        offset.height = min(max(offset.height, -maxY), maxY)
    }

    private func resetZoom(animated: Bool) {
        let apply = {
            scale = 1
            lastScale = 1
            offset = .zero
            lastOffset = .zero
        }
        if animated {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) { apply() }
        } else {
            apply()
        }
        if isPageActive { onZoomChanged(false) }
    }

    // MARK: 加载

    private func load() async {
        let src = FullscreenMediaResolver.photoSource(for: media)
        source = src
        guard let src else {
            errorText = "图片加载失败"
            return
        }
        let key = "fs-full|\(media.key)|\(src.cacheKey)"
        if let cached = ImageCache.shared.image(for: key) {
            image = cached
            errorText = nil
            return
        }
        image = nil
        errorText = nil
        do {
            var loaded: UIImage?
            switch src {
            case .localOriginal(let url), .localCompatible(let url):
                loaded = await Task.detached(priority: .userInitiated) {
                    Self.decode(fileURL: url)
                }.value
            case .remoteCompatible(let path):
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
                resetZoom(animated: false)
            } else {
                errorText = "图片加载失败"
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            errorText = "\(error.localizedDescription)\n点此重试"
        }
    }

    nonisolated private static func decode(data: Data, maxPixel: CGFloat = 2800) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        return decode(src, maxPixel: maxPixel)
    }

    nonisolated private static func decode(fileURL: URL, maxPixel: CGFloat = 2800) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return decode(src, maxPixel: maxPixel)
    }

    nonisolated private static func decode(_ src: CGImageSource, maxPixel: CGFloat = 2800) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    // MARK: 保存 / 编辑

    private func savePhoto() {
        guard !saving else { return }
        saving = true
        onMessage("正在保存…")
        let src = source
        let r = rotation
        let f = flip
        Task { @MainActor in
            do {
                let data: Data
                if MediaTransform.isIdentity(rotation: r, flip: f) {
                    data = try await loadSaveData(source: src)
                } else {
                    let base = try await loadEditableImage(source: src)
                    let rendered = MediaTransform.apply(base, rotation: r, flip: f)
                    guard let d = rendered.jpegData(compressionQuality: 0.95) else {
                        throw PhotoLibrarySaver.SaveError.noData
                    }
                    data = d
                }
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

    /// 按当前展示源保存：原图就存原图字节，兼容版就存兼容版字节
    private func loadSaveData(source: FullscreenMediaResolver.PhotoSource?) async throws -> Data {
        guard let src = source ?? FullscreenMediaResolver.photoSource(for: media) else {
            throw PhotoLibrarySaver.SaveError.noData
        }
        switch src {
        case .localOriginal(let url), .localCompatible(let url):
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                throw PhotoLibrarySaver.SaveError.noData
            }
            return data
        case .remoteCompatible(let path):
            if let file = LocalPreview.existingPhotoPreview(path: path),
               let data = try? Data(contentsOf: file), !data.isEmpty {
                return data
            }
            _ = await APIClient.shared.ensureFreshMediaToken()
            return try await APIClient.shared.mediaData(path: path)
        }
    }

    private func startEditing() {
        guard !preparingEdit else { return }
        guard let fallback = image else {
            onMessage("图片还没加载完成")
            return
        }
        guard let src = source else {
            onBeginEdit(fallback, rotation, flip)
            return
        }
        preparingEdit = true
        let r = rotation
        let f = flip
        Task {
            var chosen = fallback
            switch src {
            case .localOriginal(let url), .localCompatible(let url):
                let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                    Self.decode(fileURL: url, maxPixel: 4096)
                }.value
                if let full = decoded {
                    chosen = full
                }
            case .remoteCompatible:
                break
            }
            guard !Task.isCancelled else { preparingEdit = false; return }
            preparingEdit = false
            if isPageActive { onBeginEdit(chosen, r, f) }
        }
    }

    /// 编辑/保存需要应用方向时使用的原始像素图（尽量取高质量版本）
    private func loadEditableImage(source: FullscreenMediaResolver.PhotoSource?) async throws -> UIImage {
        guard let src = source ?? FullscreenMediaResolver.photoSource(for: media) else {
            throw PhotoLibrarySaver.SaveError.noData
        }
        switch src {
        case .localOriginal(let url), .localCompatible(let url):
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                Self.decode(fileURL: url, maxPixel: 4096)
            }.value
            guard let img = decoded else { throw PhotoLibrarySaver.SaveError.noData }
            return img
        case .remoteCompatible(let path):
            let data: Data
            if let file = LocalPreview.existingPhotoPreview(path: path),
               let saved = try? Data(contentsOf: file), !saved.isEmpty {
                data = saved
            } else {
                _ = await APIClient.shared.ensureFreshMediaToken()
                data = try await APIClient.shared.mediaData(path: path)
            }
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                Self.decode(data: data, maxPixel: 4096)
            }.value
            guard let img = decoded else { throw PhotoLibrarySaver.SaveError.noData }
            return img
        }
    }
}

// MARK: - 旋转 / 左右翻转编辑器

@MainActor
private struct FullscreenPhotoEditor: View {
    let baseImage: UIImage
    let initialRotation: Int
    let initialFlip: Int
    let onConfirm: (Int, Int) -> Void

    @State private var rotation: Int
    @State private var flip: Int
    @State private var preview: UIImage?
    @State private var rendering = false
    @State private var token = 0

    init(baseImage: UIImage, initialRotation: Int, initialFlip: Int,
         onConfirm: @escaping (Int, Int) -> Void) {
        self.baseImage = baseImage
        self.initialRotation = MediaTransform.normalize(initialRotation)
        self.initialFlip = initialFlip != 0 ? 1 : 0
        self.onConfirm = onConfirm
        _rotation = State(initialValue: MediaTransform.normalize(initialRotation))
        _flip = State(initialValue: initialFlip != 0 ? 1 : 0)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geo in
                ZStack {
                    Image(uiImage: preview ?? baseImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                    if rendering {
                        ProgressView().tint(.white)
                    }
                }
            }
            .ignoresSafeArea()

            VStack {
                HStack(spacing: 10) {
                    editorButton(title: "旋转", icon: "rotate.right") {
                        let next = MediaTransform.rotated(rotation: rotation, flip: flip, clockwiseTurns: 1)
                        rotation = next.rotation
                        flip = next.flip
                        renderPreview()
                    }
                    editorButton(title: "左右翻转", icon: "arrow.left.and.right") {
                        let next = MediaTransform.flippedHorizontally(rotation: rotation, flip: flip)
                        rotation = next.rotation
                        flip = next.flip
                        renderPreview()
                    }
                    Spacer(minLength: 6)
                    Button {
                        confirm()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Theme.primary.opacity(rendering ? 0.5 : 1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(rendering)
                    .accessibilityLabel("确定")
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                Spacer()
            }
        }
        .onAppear { preview = baseImage }
    }

    private func editorButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background(Color.black.opacity(0.55))
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private func renderPreview() {
        token += 1
        let current = token
        let r = rotation
        let f = flip
        if r == 0 && f == 0 {
            preview = baseImage
            rendering = false
            return
        }
        rendering = true
        let base = baseImage
        Task.detached(priority: .userInitiated) {
            let out = MediaTransform.apply(base, rotation: r, flip: f)
            await MainActor.run {
                guard current == token else { return }
                preview = out
                rendering = false
            }
        }
    }

    private func confirm() {
        guard !rendering else { return }
        onConfirm(rotation, flip)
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

/// 全屏视频播放时使用 playback 音频会话：不受静音键影响，有声音；
/// 相册详情里非全屏播放由 VideoSurface 显式 isMuted = true。
enum FullscreenAudio {
    static func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            DebugLog.warn("全屏视频音频会话配置失败：\(error.localizedDescription)")
        }
    }

    static func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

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
        FullscreenAudio.activate()
        let p = AVPlayer(url: url)
        p.isMuted = false
        p.volume = 1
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

struct PlayerLayerView: UIViewRepresentable {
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
