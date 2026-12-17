import AVFoundation
import ImageIO
import UIKit

/// 本机展示版缓存：**只存压缩后的兼容版**，负责「打开就能看」。
///
/// - 照片：本地导入的素材会生成 `<uuid>.jpg`（长边 1600px）；从服务器加载的兼容图
///   按素材路径落成 `p-<文件名>.jpg`（浏览版/缩略图原样保存）。
///   相册封面、缩略图条、详情页默认展示都能直接读盘，并且统一计入「本地缓存 → 兼容预览」。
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

    /// 兼容预览目录（供「本地缓存」按账号统计/清理）
    static var cacheDirectoryURL: URL { cacheDir }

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

    // MARK: - 远程照片的兼容版（浏览图 / 缩略图）

    /// 用素材路径（`/uploads/xxx_v.jpg` 或裸文件名）推导稳定的缓存文件名。
    /// 服务端派生文件按内容哈希命名，同一个 URL 永远对应同一张图。
    static func photoCacheKey(path: String) -> String? {
        var s = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            s = String(s[..<cut])
        }
        if s.contains("://"), let u = URL(string: s) {
            s = u.lastPathComponent
        } else {
            s = (s as NSString).lastPathComponent
        }
        let base = (s as NSString).deletingPathExtension
        let safe = base
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        return safe.isEmpty ? nil : safe
    }

    private static func photoPreviewURL(key: String) -> URL {
        cacheDir.appendingPathComponent("p-\(key).jpg")
    }

    /// 已经在磁盘上的远程兼容图（同步查询，界面渲染时用）
    static func existingPhotoPreview(path: String) -> URL? {
        guard let key = photoCacheKey(path: path) else { return nil }
        let url = photoPreviewURL(key: key)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 把下载到的兼容图原样落盘（不重新编码），下次进相册/详情直接读本地
    @discardableResult
    static func savePhotoPreview(path: String, data: Data) -> URL? {
        guard let key = photoCacheKey(path: path), data.count > 64 else { return nil }
        let dst = photoPreviewURL(key: key)
        if FileManager.default.fileExists(atPath: dst.path) { return dst }
        do {
            try data.write(to: dst, options: .atomic)
            return dst
        } catch {
            return nil
        }
    }

    static func removePhotoPreview(path: String?) {
        guard let path, let key = photoCacheKey(path: path) else { return }
        try? FileManager.default.removeItem(at: photoPreviewURL(key: key))
    }

    /// 素材被删除 / 相册被删除时，把它对应的几张兼容图一起清掉
    static func removePhotoPreviews(for media: MediaItem) {
        removePhotoPreview(path: media.storage_key)
        removePhotoPreview(path: media.thumb_key)
        removePhotoPreview(path: media.view_key)
        removePhotoPreview(path: media.poster_key)
    }

    // MARK: - 封面 / 照片压缩版

    /// 已经在缓存里的封面（同步查询，界面渲染时用）
    static func existingPoster(mediaUuid: String) -> String? {
        guard !mediaUuid.isEmpty else { return nil }
        let path = posterURL(mediaUuid: mediaUuid).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// 生成封面（也就是照片的压缩展示版）；已有就直接返回，失败返回 nil。
    /// 用信号量限制同时解码的数量：一次导入上百条时逐条跑，避免多张大图同时
    /// 解码把内存顶爆；单张速度不变，用户感知不到。
    @discardableResult
    static func makePoster(mediaUuid: String, fileURL: URL, isVideo: Bool) async -> String? {
        guard !mediaUuid.isEmpty, FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        if let hit = existingPoster(mediaUuid: mediaUuid) { return hit }
        await PosterLimiter.shared.acquire()
        let result = await generatePoster(mediaUuid: mediaUuid, fileURL: fileURL, isVideo: isVideo)
        await PosterLimiter.shared.release()
        return result
    }

    private static func generatePoster(mediaUuid: String, fileURL: URL, isVideo: Bool) async -> String? {
        if let hit = existingPoster(mediaUuid: mediaUuid) { return hit }
        let image: UIImage?
        if isVideo {
            image = await videoFrame(fileURL)
        } else {
            image = autoreleasepool { photoThumb(fileURL) }
        }
        guard let img = image else { return nil }
        let data: Data? = autoreleasepool { img.jpegData(compressionQuality: 0.82) }
        guard let data else { return nil }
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
    /// 非会员本地素材的 uuid：它们的封面/原片只在本机，清理缓存时不能删
    private static var protectedPosters: Set<String> = []

    static func setProtectedMedia(_ uuids: Set<String>) {
        lock.lock()
        protectedPosters = uuids
        lock.unlock()
    }

    private static func currentProtected() -> Set<String> {
        lock.lock()
        let s = protectedPosters
        lock.unlock()
        return s
    }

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
            if installed != nil {
                DebugLog.info("视频兼容版已缓存 uuid=\(mediaUuid) path=\(remotePath)")
            } else {
                DebugLog.warn("视频兼容版保存失败 uuid=\(mediaUuid) path=\(remotePath)")
            }
            return installed
        } catch {
            DebugLog.warn("视频兼容版下载失败 uuid=\(mediaUuid) path=\(remotePath) err=\(error.localizedDescription)")
            await TransferCenter.shared.finish(job, error: "下载失败")
            return nil
        }
    }

    /// 进详情页时把这一处的视频先拉到本地，用户滑到哪条都能立刻播。
    /// 包括正在播放的那条：边播边下，播完/退出后兼容版就留在本机，
    /// 下次再进这个相册就不必重新等待网络缓冲。
    static func prefetchVideos(_ jobs: [(uuid: String, path: String?, title: String)]) async {
        for job in jobs {
            if Task.isCancelled { return }
            guard !job.uuid.isEmpty else { continue }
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

    static func clearAll(preserving mediaUuids: Set<String> = [],
                         preservingStems: Set<String> = []) {
        let fm = FileManager.default
        var keep = preservingStems.union(currentProtected())
        for u in mediaUuids {
            keep.insert(u)
            keep.insert("v-\(u)")
        }
        guard let items = try? fm.contentsOfDirectory(at: cacheDir,
                                                     includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return }
        for url in items {
            let stem = (url.lastPathComponent as NSString).deletingPathExtension
            if keep.contains(stem) { continue }
            try? fm.removeItem(at: url)
        }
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
        let keep = currentProtected()

        for f in files.sorted(by: { $0.used < $1.used }) {
            if total <= quotaBytes { break }
            let stem = (f.url.lastPathComponent as NSString).deletingPathExtension
            if keep.contains(stem) { continue }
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
    /// 简单并发闸门：同一时刻最多 2 张封面在解码/抽帧
    private actor PosterLimiter {
        static let shared = PosterLimiter(limit: 2)
        private let limit: Int
        private var active = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) { self.limit = limit }

        func acquire() async {
            if active < limit {
                active += 1
                return
            }
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        }

        func release() {
            if waiters.isEmpty {
                active -= 1
            } else {
                let next = waiters.removeFirst()
                next.resume()
            }
        }
    }
}
