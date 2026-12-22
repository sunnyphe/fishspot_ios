import ImageIO
import SwiftUI
import UIKit

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() { cache.countLimit = 400 }

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func store(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }
    func removeAll() { cache.removeAllObjects() }
}

/// 带内存缓存的远程图片。
///
/// 入参是**素材路径**（`/uploads/x.jpg` 或裸文件名），不是 URL：
/// 签名参数 `t=` 会随 mediaToken 续签变化，用路径做 key 才能命中同一张图的缓存。
///
/// `localPath` 是同一张图的本机封面（还没上传完的素材）：给了它就先读本机文件，
/// 不走网络也不用签名，所以「导入完立刻就能看到照片」。
struct RemoteImage: View {
    let path: String?
    var contentMode: ContentMode = .fill
    var localPath: String? = nil
    /// 解码上限（长边像素）。看「原图」时给 2400：既保留细节，也不会因为
    /// 一张 50MP 的 JPEG 直接吃掉几百 MB 内存被系统杀掉
    var maxPixel: CGFloat? = nil
    /// 素材在 App 内手动调整的方向（先水平翻转，再顺时针旋转 90°×rotation）
    var rotation: Int? = nil
    var flip: Int? = nil

    @State private var image: UIImage?
    @State private var errorText: String?
    @State private var attempt = 0

    private var orientationTag: String {
        let r = MediaTransform.normalize(rotation)
        let f = (flip ?? 0) != 0 ? 1 : 0
        return "|r\(r)f\(f)"
    }

    private var cacheKey: String {
        let base = path ?? localPath ?? ""
        if let maxPixel = maxPixel {
            return base + "|\(Int(maxPixel))" + orientationTag
        }
        return base + orientationTag
    }

    var body: some View {
        ZStack {
            Theme.chipBg.opacity(0.55)
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if let text = errorText {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                    Text(text)
                        .font(.system(size: 10))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 6)
                }
                .foregroundColor(Theme.ink2.opacity(0.85))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture { attempt += 1 }
            } else {
                ProgressView().scaleEffect(0.7)
            }
        }
        .task(id: "\(cacheKey)|\(attempt)") {
            await load()
        }
    }

    private func load() async {
        // 本机封面优先：上传完成前素材只在手机上
        let localKey = localPath.map { "local:\($0)|\(maxPixel.map { Int($0) } ?? 0)" + orientationTag } ?? ""
        if let local = localPath, !local.isEmpty,
           let cached = ImageCache.shared.image(for: localKey) {
            image = cached
            errorText = nil
            return
        }
        if let local = localPath, !local.isEmpty, FileManager.default.fileExists(atPath: local) {
            if let img = decode(fileURL: URL(fileURLWithPath: local)).map({ MediaTransform.apply($0, rotation: rotation, flip: flip) }) {
                ImageCache.shared.store(img, for: localKey)
                image = img
                errorText = nil
                return
            }
        }
        guard let path = path, !path.isEmpty else {
            image = nil
            errorText = "无素材"
            return
        }
        if let cached = ImageCache.shared.image(for: cacheKey) {
            image = cached
            errorText = nil
            return
        }
        // 兼容预览落盘缓存：加载过一次后，重进相册/详情直接读本地，
        // 也统一计入「我的 → 本地缓存 → 兼容预览」。
        if let file = LocalPreview.existingPhotoPreview(path: path),
           let img = decode(fileURL: file).map({ MediaTransform.apply($0, rotation: rotation, flip: flip) }) {
            ImageCache.shared.store(img, for: cacheKey)
            image = img
            errorText = nil
            return
        }
        image = nil
        errorText = nil
        do {
            let data = try await APIClient.shared.mediaData(path: path)
            if let img = decode(data: data).map({ MediaTransform.apply($0, rotation: rotation, flip: flip) }) {
                LocalPreview.savePhotoPreview(path: path, data: data)
                ImageCache.shared.store(img, for: cacheKey)
                image = img
                errorText = nil
            } else {
                DebugLog.warn("图片解析失败 path=\(path)")
                errorText = "图片解析失败，点此重试"
            }
        } catch {
            DebugLog.warn("图片加载失败 path=\(path) err=\(error.localizedDescription)")
            errorText = "\(error.localizedDescription)\n点此重试"
        }
    }

    private func decode(data: Data) -> UIImage? {
        guard let maxPixel = maxPixel else { return UIImage(data: data) }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(src, maxPixel: maxPixel)
    }

    private func decode(fileURL: URL) -> UIImage? {
        guard let maxPixel = maxPixel else { return UIImage(contentsOfFile: fileURL.path) }
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return thumbnail(src, maxPixel: maxPixel)
    }

    private func thumbnail(_ src: CGImageSource, maxPixel: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
