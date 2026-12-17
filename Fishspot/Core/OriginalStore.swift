import Foundation

/// 本地媒体缓存统计：原图档案与兼容预览共用同一套口径，
/// 「我的 → 本地缓存」直接把它摊成几张卡片。
struct MediaCacheUsage {
    var count = 0
    var photos = 0
    var videos = 0
    var bytes: Int64 = 0

    var isEmpty: Bool { count == 0 }
}

/// 「原图 / 原片」的本机档案。
///
/// 约定（和产品要求一致）：
/// - 本地导入的素材，App 里本来就存着原图；上传完成后队列会清掉中间文件，
///   所以成功时把原片**移进**这里，而不是直接删掉。
/// - 用户点过「原图」的远程素材，下载完也落在这里；
///   之后再预览同一条素材，直接读本机原图，不再重复下载。
/// - 只存原片，不做二次编码；卸载 App 或清理缓存后自然回到「服务器兼容版」。
///
/// 目录放在 Application Support（Caches 会被系统随时回收），并按媒体 uuid 命名：
/// `<uuid>.<ext>`。照片用 ImageIO 按内容解码，扩展名只是给视频播放器认容器用的。
enum OriginalStore {
    static let videoExts: Set<String> = ["mp4", "mov", "m4v"]

    private static let fm = FileManager.default

    /// 原图档案目录（供「本地缓存」按账号统计/清理）
    static var directoryURL: URL { dir }

    private static var dir: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let d = base.appendingPathComponent("FishspotOriginals", isDirectory: true)
        if !fm.fileExists(atPath: d.path) {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = d
            try? mutable.setResourceValues(values)
        }
        return d
    }

    /// 媒体在本机的档案名。优先用跨端一致的 uuid；
    /// 万一还没有 uuid（很早期的素材），退到 storage_key 的文件名。
    static func cacheKey(mediaUuid: String?, storageKey: String? = nil) -> String? {
        let raw: String
        if let u = mediaUuid?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            raw = u
        } else if let k = storageKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
            // storage_key 通常是 `abc.jpg`；去掉扩展名，避免存成 `abc.jpg.jpg`
            raw = ((k as NSString).lastPathComponent as NSString).deletingPathExtension
        } else {
            return nil
        }
        let safe = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        return safe.isEmpty ? nil : safe
    }

    private static func ext(fromStorageKey key: String?, fallback: String) -> String {
        var s = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            s = String(s[..<cut])
        }
        if s.contains("://"), let u = URL(string: s) {
            s = u.lastPathComponent
        } else {
            s = (s as NSString).lastPathComponent
        }
        let e = (s as NSString).pathExtension.lowercased()
        guard !e.isEmpty, e.count <= 6,
              e.allSatisfy({ $0.isLetter || $0.isNumber }) else { return fallback }
        return e
    }

    // MARK: - 查询

    /// 已落盘的原图 / 原片（同步查询，界面渲染时用）
    static func fileURL(cacheKey key: String) -> URL? {
        guard !key.isEmpty else { return nil }
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }
        guard let name = names.first(where: { $0 == key || $0.hasPrefix(key + ".") }) else { return nil }
        let url = dir.appendingPathComponent(name)
        return fm.fileExists(atPath: url.path) ? url : nil
    }

    static func fileURL(for media: MediaItem) -> URL? {
        guard let key = cacheKey(mediaUuid: media.uuid, storageKey: media.storage_key) else { return nil }
        return fileURL(cacheKey: key)
    }

    static func hasOriginal(for media: MediaItem) -> Bool {
        fileURL(for: media) != nil
    }

    // MARK: - 写入

    /// 照片原图：原样落盘（不重新编码，避免二次损失）
    @discardableResult
    static func saveImage(data: Data, mediaUuid: String?, storageKey: String?) -> URL? {
        guard let key = cacheKey(mediaUuid: mediaUuid, storageKey: storageKey),
              !data.isEmpty else { return nil }
        if let existing = fileURL(cacheKey: key) { return existing }
        let e = ext(fromStorageKey: storageKey, fallback: "jpg")
        let dst = dir.appendingPathComponent("\(key).\(e)")
        do {
            try data.write(to: dst, options: .atomic)
            return dst
        } catch {
            return nil
        }
    }

    /// 视频原片：把下载到临时目录的文件搬进来。
    /// 这一步同时解决了「临时文件没有扩展名，AVPlayer 认不出容器」的问题。
    @discardableResult
    static func installVideo(tempURL: URL, mediaUuid: String?, storageKey: String?) -> URL? {
        guard fm.fileExists(atPath: tempURL.path),
              let key = cacheKey(mediaUuid: mediaUuid, storageKey: storageKey) else { return nil }
        if let existing = fileURL(cacheKey: key) {
            try? fm.removeItem(at: tempURL)
            return existing
        }
        let fallbackExt = tempURL.pathExtension.isEmpty ? "mp4" : tempURL.pathExtension.lowercased()
        let e = ext(fromStorageKey: storageKey, fallback: fallbackExt)
        let dst = dir.appendingPathComponent("\(key).\(e)")
        do {
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: tempURL, to: dst)
            return dst
        } catch {
            do {
                try fm.copyItem(at: tempURL, to: dst)
                try? fm.removeItem(at: tempURL)
                return dst
            } catch {
                try? fm.removeItem(at: tempURL)
                return nil
            }
        }
    }

    /// 上传完成的本地导入素材：把队列里的原片移进档案。
    /// 必须在 `UploadStore.removePayload` 之前调用，否则文件已经被删了。
    @discardableResult
    static func adopt(task: UploadTask, payload: URL) -> URL? {
        guard fm.fileExists(atPath: payload.path),
              let key = cacheKey(mediaUuid: task.mediaUuid) else { return nil }
        if let existing = fileURL(cacheKey: key) {
            try? fm.removeItem(at: payload)
            return existing
        }
        let fallback = task.isVideo ? "mp4" : "jpg"
        let e = ext(fromStorageKey: task.ext, fallback: fallback)
        let dst = dir.appendingPathComponent("\(key).\(e)")
        do {
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: payload, to: dst)
            return dst
        } catch {
            do {
                try fm.copyItem(at: payload, to: dst)
                try? fm.removeItem(at: payload)
                return dst
            } catch {
                return nil
            }
        }
    }

    private static func normalizedExt(_ raw: String, fallback: String) -> String {
        let e = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !e.isEmpty, e.count <= 6, e.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            return fallback
        }
        return e
    }

    /// 非会员本地素材：导入/拍照得到的原片直接搬进档案（不做二次编码）。
    /// 文件按 `<mediaUuid>.<ext>` 命名，之后预览、编辑、删除都只在本机完成。
    @discardableResult
    static func adoptLocal(source: URL, mediaUuid: String, ext: String, isVideo: Bool) -> URL? {
        guard fm.fileExists(atPath: source.path),
              let key = cacheKey(mediaUuid: mediaUuid) else { return nil }
        let fallback = isVideo ? "mp4" : "jpg"
        let e = normalizedExt(ext, fallback: fallback)
        let dst = dir.appendingPathComponent("\(key).\(e)")
        do {
            if let existing = fileURL(cacheKey: key), existing.path != dst.path {
                try? fm.removeItem(at: existing)
            }
            try? fm.removeItem(at: dst)
            do {
                try fm.moveItem(at: source, to: dst)
            } catch {
                try fm.copyItem(at: source, to: dst)
                try? fm.removeItem(at: source)
            }
            return dst
        } catch {
            return nil
        }
    }

    // MARK: - 清理

    static func remove(cacheKey key: String) {
        guard let url = fileURL(cacheKey: key) else { return }
        try? fm.removeItem(at: url)
    }

    static func remove(for media: MediaItem) {
        guard let url = fileURL(for: media) else { return }
        try? fm.removeItem(at: url)
    }

    /// 清空原图档案；`preserving` 里的 media uuid 是非会员本地素材，必须保留
    static func clearAll(preserving keys: Set<String> = []) {
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names {
            let stem = (name as NSString).deletingPathExtension
            if keys.contains(stem) { continue }
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - 统计

    static func usage() -> MediaCacheUsage {
        var u = MediaCacheUsage()
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return u }
        for name in names {
            if name.hasPrefix(".") { continue }
            let url = dir.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            u.count += 1
            u.bytes += Int64(size)
            if videoExts.contains((name as NSString).pathExtension.lowercased()) {
                u.videos += 1
            } else {
                u.photos += 1
            }
        }
        return u
    }
}
