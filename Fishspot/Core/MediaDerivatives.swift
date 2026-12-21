import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// 上传前在本机生成好的媒体衍生文件。
///
/// 服务器（2C2G 轻量 ECS）只负责合并原片、落盘与业务入库，不再用 Pillow/ffmpeg
/// 解码大图或转码视频；缩略图、浏览图、视频封面、720p H.264 播放版都在这里生成，
/// 生成结果缓存在 Caches 下，断点续传/进程重启后可直接复用。
enum MediaDerivatives {
    struct Meta: Codable, Equatable {
        var lat: Double?
        var lng: Double?
        var shotAt: String
        var duration: String
        var pxW: Int
        var pxH: Int
    }

    struct FilePart {
        let kind: String
        let url: URL
        let mime: String
    }

    struct Prepared {
        let files: [FilePart]
        let meta: Meta
    }

    private static let fm = FileManager.default

    private static var root: URL {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("FishspotUploadDerivatives", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func directoryURL(taskID: String) -> URL {
        let safe = taskID.map { ch -> Character in
            (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") ? ch : "_"
        }
        return root.appendingPathComponent(String(safe), isDirectory: true)
    }

    private static func metaURL(taskID: String) -> URL {
        directoryURL(taskID: taskID).appendingPathComponent("meta.json")
    }

    private static func requiredNames(isVideo: Bool) -> [String] {
        isVideo ? ["poster.jpg", "play.mp4"] : ["thumb.jpg", "view.jpg"]
    }

    /// 衍生文件与元数据都齐全（上次已生成，或上次传完一部分后重启）
    static func isPrepared(taskID: String, isVideo: Bool) -> Bool {
        let dir = directoryURL(taskID: taskID)
        guard fm.fileExists(atPath: metaURL(taskID: taskID).path) else { return false }
        for name in requiredNames(isVideo: isVideo) {
            let p = dir.appendingPathComponent(name).path
            guard fm.fileExists(atPath: p) else { return false }
            let size = ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else { return false }
        }
        return true
    }

    static func loadMeta(taskID: String) -> Meta? {
        guard let data = try? Data(contentsOf: metaURL(taskID: taskID)) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    static func remove(taskID: String) {
        try? fm.removeItem(at: directoryURL(taskID: taskID))
    }

    /// 清掉没有对应待上传任务的残留衍生目录（崩溃、任务取消后可能留下）
    static func prune(keeping taskIDs: Set<String>) {
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where !taskIDs.contains(name) {
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// 生成（或复用）一条任务的全部本机处理结果。
    static func prepare(taskID: String, isVideo: Bool, sourceURL: URL,
                        lat: Double?, lng: Double?, shotAt: Date?) async throws -> Prepared {
        if isPrepared(taskID: taskID, isVideo: isVideo), let meta = loadMeta(taskID: taskID) {
            return Prepared(files: files(taskID: taskID, isVideo: isVideo), meta: meta)
        }
        let dir = directoryURL(taskID: taskID)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tag = await GeoReader.read(sourceURL, isVideo: isVideo)
        let finalLat = lat ?? tag?.lat
        let finalLng = lng ?? tag?.lng
        let finalShot = shotAt ?? tag?.shotAt ?? Date()

        let meta: Meta
        if isVideo {
            let poster = dir.appendingPathComponent("poster.jpg")
            let play = dir.appendingPathComponent("play.mp4")
            try await ShareConversion.makeVideoPoster(source: sourceURL, destination: poster)
            try await ShareConversion.exportVideo(source: sourceURL, destination: play)
            let info = await videoInfo(sourceURL)
            meta = Meta(
                lat: finalLat,
                lng: finalLng,
                shotAt: formatShot(finalShot),
                duration: formatDuration(info.duration),
                pxW: info.width,
                pxH: info.height
            )
        } else {
            let thumb = dir.appendingPathComponent("thumb.jpg")
            let view = dir.appendingPathComponent("view.jpg")
            try await ShareConversion.makeJPEG(source: sourceURL, maxPixel: 640,
                                               quality: 0.80, destination: thumb)
            try await ShareConversion.makeJPEG(source: sourceURL, maxPixel: 1920,
                                               quality: 0.86, destination: view)
            let dims = photoDimensions(sourceURL)
            meta = Meta(
                lat: finalLat,
                lng: finalLng,
                shotAt: formatShot(finalShot),
                duration: "",
                pxW: dims.0,
                pxH: dims.1
            )
        }
        let data = try JSONEncoder().encode(meta)
        try data.write(to: metaURL(taskID: taskID), options: .atomic)
        return Prepared(files: files(taskID: taskID, isVideo: isVideo), meta: meta)
    }

    static func files(taskID: String, isVideo: Bool) -> [FilePart] {
        let dir = directoryURL(taskID: taskID)
        if isVideo {
            return [
                FilePart(kind: "poster", url: dir.appendingPathComponent("poster.jpg"), mime: "image/jpeg"),
                FilePart(kind: "play", url: dir.appendingPathComponent("play.mp4"), mime: "video/mp4"),
            ]
        }
        return [
            FilePart(kind: "thumb", url: dir.appendingPathComponent("thumb.jpg"), mime: "image/jpeg"),
            FilePart(kind: "view", url: dir.appendingPathComponent("view.jpg"), mime: "image/jpeg"),
        ]
    }

    // MARK: - 元数据

    private static func formatShot(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let sec = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }

    /// 照片方向校正后的原始像素尺寸（EXIF orientation 5–8 宽高互换）
    private static func photoDimensions(_ url: URL) -> (Int, Int) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return (0, 0)
        }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) { return (h, w) }
        return (w, h)
    }

    private static func videoInfo(_ url: URL) async -> (width: Int, height: Int, duration: Double) {
        let asset = AVURLAsset(url: url)
        var width = 0
        var height = 0
        var duration = 0.0
        if let d = try? await asset.load(.duration) {
            let sec = CMTimeGetSeconds(d)
            if sec.isFinite, sec > 0 { duration = sec }
        }
        if let tracks = try? await asset.loadTracks(withMediaType: .video),
           let track = tracks.first {
            let natural = (try? await track.load(.naturalSize)) ?? .zero
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let rect = CGRect(origin: .zero, size: natural).applying(transform)
            width = Int(abs(rect.width).rounded())
            height = Int(abs(rect.height).rounded())
            if width == 0 || height == 0 {
                width = Int(abs(natural.width).rounded())
                height = Int(abs(natural.height).rounded())
            }
        }
        return (width, height, duration)
    }
}
