import AVFoundation
import ImageIO
import UIKit

/// 本机展示版缓存：**只存压缩后的兼容版**，负责「打开就能看」。
///
/// - 照片：`<uuid>.jpg`，长边 1600px。相册封面、缩略图条、详情页默认展示都用这一张，
///   所以「导入完立刻能看到」，之后也不必再下载 1920 的浏览版。
/// - 视频：`v-<uuid>.mp4`，服务端转码好的 720p H.264（`play_key`）下载到本地。
///   详情页默认播的是这个文件，不走网络、不用等缓冲。
/// - 原图 / 原片：**不在这里**。用户点「原图」后才由 `OriginalStore` 落盘；
///   一旦落盘，后续预览会跳过这里的压缩版，直接读原图。
///
/// 缓存目录整体有上限（`quotaBytes`），超了按「最久没用」先删：
/// 手机空间有限，宁可下次重新下 720p，也不要把用户相册塞满。
enum LocalPreview {
    private static let maxPixel: CGFloat = 1600
    /// 整个缓存目录的上限：超了按最久没用先淘汰
    private static let quotaBytes: Int64 = 512 * 1024 * 1024

    // MARK: - 目录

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

    private static func videoURL(mediaUuid: String) -> URL {
        cacheDir.appendingPathComponent("v-\(mediaUuid).mp4")
    }

    // MARK: - 封面 / 照片压缩版

    /// 已经在缓存里的封面（同步查询，界面渲染时用）
    static func existingPoster(mediaUuid: String) -> String? {
        guard !mediaUuid.isEmpty else { return nil }
        let path = posterURL(mediaUuid: mediaUuid).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// 生成封面（也就是照片的压缩展示版）；已有就直接返回，失败返回 nil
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

    /// 队列里的任务被删掉 / 用户删了素材时，封面也跟着清
    static func removePoster(mediaUuid: String) {
        guard !mediaUuid.isEmpty else { return }
        try? FileManager.default.removeItem(at: posterURL(mediaUuid: mediaUuid))
        dropVideoPreview(mediaUuid: mediaUuid)
    }

    // MARK: - 视频的本地兼容版（720p）

    /// 本地已下载的 720p 视频（同步查询）
    static func videoPreviewURL(mediaUuid: String) -> URL? {
        guard !mediaUuid.isEmpty else { return nil }
        let url = videoURL(mediaUuid: mediaUuid)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    static func saveVideoPreview(mediaUuid: String, data: Data) -> URL? {
        guard !mediaUuid.isEmpty, data.count > 1024 else { return nil }
        let dst = videoURL(mediaUuid: mediaUuid)
        do {
            try data.write(to: dst, options: .atomic)
            return dst
        } catch {
            return nil
        }
    }

    /// 把下载到临时目录的文件搬到缓存目录（大视频走这条，不经过内存）
    @discardableResult
    static func installVideoPreview(mediaUuid: String, tempURL: URL) -> URL? {
        guard !mediaUuid.isEmpty else { return nil }
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: tempURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 1024 else {
            try? fm.removeItem(at: tempURL)
            return nil
        }
        let dst = videoURL(mediaUuid: mediaUuid)
        try? fm.removeItem(at: dst)
        do {
            try fm.moveItem(at: tempURL, to: dst)
            return dst
        } catch {
            try? fm.removeItem(at: tempURL)
            return nil
        }
    }

    static func dropVideoPreview(mediaUuid: String) {
        guard !mediaUuid.isEmpty else { return }
        try? FileManager.default.removeItem(at: videoURL(mediaUuid: mediaUuid))
    }

    // MARK: - 并发去重

    private static let lock = NSLock()
    private static var inFlight: Set<String> = []

    /// 下载某条视频的 720p 版本到本地；已有或正在下就返回 nil（拿到 1 的调用方负责后续）。
    /// `title` 只用于「同步队列」里那条下载记录的名字。
    static func ensureVideoPreview(mediaUuid: String, remotePath: String?,
                                   title: String = "视频") async -> URL? {
        guard !mediaUuid.isEmpty else { return nil }
        if let hit = videoPreviewURL(mediaUuid: mediaUuid) { return hit }
        guard let remotePath, !remotePath.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        lock.lock()
        if inFlight.contains(mediaUuid) {
            lock.unlock()
            return nil
        }
        inFlight.insert(mediaUuid)
        lock.unlock()
        defer {
            lock.lock()
            inFlight.remove(mediaUuid)
            lock.unlock()
        }

        let job = await TransferCenter.shared.begin(title: title, detail: "视频 720p")
        do {
            let tmp = try await APIClient.shared.mediaDownload(path: remotePath) { p in
                Task { @MainActor in TransferCenter.shared.update(job, progress: p) }
            }
            let installed = installVideoPreview(mediaUuid: mediaUuid, tempURL: tmp)
            await TransferCenter.shared.finish(job, error: installed == nil ? "保存到本机失败" : nil)
            return installed
        } catch {
            await TransferCenter.shared.finish(job, error: "下载失败")
            return nil
        }
    }

    /// 进详情页时把这一处的视频先拉到本地，用户滑到哪条都能立刻播。
    /// 串行 + 低优先级：不跟正在播放的那条抢带宽。
    static func prefetchVideos(_ jobs: [(uuid: String, path: String?, title: String)],
                               skipping: String? = nil) async {
        for job in jobs {
            if Task.isCancelled { return }
            guard job.uuid != skipping, !job.uuid.isEmpty else { continue }
            if videoPreviewURL(mediaUuid: job.uuid) != nil { continue }
            _ = await ensureVideoPreview(mediaUuid: job.uuid,
                                         remotePath: job.path,
                                         title: job.title)
        }
    }

    // MARK: - 统计 / 清理

    /// 「本地缓存」页用的占用情况
    static func usage() -> MediaCacheUsage {
        var u = MediaCacheUsage()
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: cacheDir,
                                                     includingPropertiesForKeys: [.fileSizeKey],
                                                     options: [.skipsHiddenFiles]) else { return u }
        for url in items {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            u.count += 1
            u.bytes += Int64(size)
            if url.lastPathComponent.hasPrefix("v-") {
                u.videos += 1
            } else {
                u.photos += 1
            }
        }
        return u
    }

    static func clearAll() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: cacheDir,
                                                     includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return }
        for url in items { try? fm.removeItem(at: url) }
    }

    // MARK: - 空间回收

    /// 超过上限就按「最久没访问」删，直到回到上限以内（启动时跑一次即可）
    static func enforceQuota() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let items = try? fm.contentsOfDirectory(at: cacheDir,
                                                     includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles]) else { return }

        var files: [(url: URL, size: Int64, used: Date)] = []
        var total: Int64 = 0
        for url in items {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let size = Int64(v.fileSize ?? 0)
            total += size
            files.append((url, size, v.contentModificationDate ?? .distantPast))
        }
        guard total > quotaBytes else { return }

        for f in files.sorted(by: { $0.used < $1.used }) {
            if total <= quotaBytes { break }
            try? fm.removeItem(at: f.url)
            total -= f.size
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
