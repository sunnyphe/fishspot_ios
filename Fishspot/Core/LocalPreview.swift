import AVFoundation
import ImageIO
import UIKit

/// 上传完成前，素材还只在本机队列里。为了让详情页「导入完就能看、能播」，
/// 需要两样东西：
///
/// 1. **原文件路径**：照片和视频都直接读队列里的原片，所以视频不转码也能立刻播；
/// 2. **一张封面图**：照片按 1600px 降采样、视频取第 0.3 秒首帧，存到 Caches，
///    给相册封面、缩略条和播放器的占位用（原片动辄几 MB，不能直接往网格里塞）。
enum LocalPreview {
    private static let maxPixel: CGFloat = 1600

    private static var cacheDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("FishspotLocalPosters", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func posterURL(mediaUuid: String) -> URL {
        cacheDir.appendingPathComponent("\(mediaUuid).jpg")
    }

    /// 已经在缓存里的封面（同步查询，界面渲染时用）
    static func existingPoster(mediaUuid: String) -> String? {
        guard !mediaUuid.isEmpty else { return nil }
        let path = posterURL(mediaUuid: mediaUuid).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// 生成封面；已有就直接返回，失败返回 nil（界面会退化成占位块）
    @discardableResult
    static func makePoster(mediaUuid: String, fileURL: URL, isVideo: Bool) async -> String? {
        guard !mediaUuid.isEmpty, FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        if let hit = existingPoster(mediaUuid: mediaUuid) { return hit }

        let image = isVideo ? await videoFrame(fileURL) : photoThumb(fileURL)
        guard let img = image, let data = img.jpegData(compressionQuality: 0.82) else { return nil }
        let dst = posterURL(mediaUuid: mediaUuid)
        do {
            try data.write(to: dst, options: .atomic)
        } catch {
            return nil
        }
        return dst.path
    }

    /// 队列里的任务被删掉/上传完成后，封面缓存也跟着清
    static func removePoster(mediaUuid: String) {
        guard !mediaUuid.isEmpty else { return }
        try? FileManager.default.removeItem(at: posterURL(mediaUuid: mediaUuid))
    }

    /// 清掉没有任何任务引用的封面文件（崩溃、手动删任务后可能留下）
    static func vacuum(keeping mediaUuids: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        for name in names where name.hasSuffix(".jpg") {
            let uuid = String(name.dropLast(4))
            if !mediaUuids.contains(uuid) {
                try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(name))
            }
        }
    }

    // MARK: - 取图

    private static func photoThumb(_ url: URL) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func videoFrame(_ url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.6, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.6, preferredTimescale: 600)
        let time = CMTime(seconds: 0.3, preferredTimescale: 600)
        return await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
            gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cg, _, _, _ in
                // 保住 gen，否则它可能在回调前被释放，图像生成直接被取消
                _ = gen
                cont.resume(returning: cg.map { UIImage(cgImage: $0) })
            }
        }
    }
}
