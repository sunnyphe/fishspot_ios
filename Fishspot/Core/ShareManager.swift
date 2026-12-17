import AVFoundation
import Foundation
import ImageIO
import UIKit

/// 一条待处理的分享素材：分享链接已经先生成并交给系统分享面板，
/// 这里在后台把素材转成兼容格式（照片 JPEG / 视频 H.264 MP4）再上传到分享页。
struct ShareUploadTask: Codable, Identifiable, Equatable {
    let token: String
    let uid: String
    let kind: String
    var sourcePath: String
    var posterPath: String? = nil
    var posterDone: Bool = false
    var posterAttempts: Int = 0
    var attempts: Int = 0
    var lastError: String = ""
    var createdAt: Double = Date().timeIntervalSince1970

    var id: String { "\(token)|\(uid)" }
    var isVideo: Bool { kind == "video" }
}

/// 分享的异步素材处理：
/// - `POST /api/shares` 只带轻量信息，立刻返回链接；
/// - 需要转换/上传的素材落盘成任务，先上传低清封面（分享页显示模糊占位），
///   再转换并上传兼容版，分享页轮询后就地切换成清晰照片/可播视频；
/// - 会员的云端素材由服务端直接引用，不会进入这里。
@MainActor
final class ShareManager: ObservableObject {
    static let shared = ShareManager()

    @Published private(set) var tasks: [ShareUploadTask] = []
    private(set) var accountId: Int?

    private let fm = FileManager.default
    private var mediaWorker: Task<Void, Never>?
    private var posterWorker: Task<Void, Never>?
    private var bgAssertions = 0
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    private var root: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let d = base.appendingPathComponent("FishspotShare", isDirectory: true)
        if !fm.fileExists(atPath: d.path) {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var m = d
            try? m.setResourceValues(values)
        }
        return d
    }

    private var posterDir: URL {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let d = base.appendingPathComponent("FishspotSharePosters", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private var renderDir: URL {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let d = base.appendingPathComponent("FishspotShareRender", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func manifestURL(_ acc: Int) -> URL {
        root.appendingPathComponent("tasks-\(acc).json")
    }

    // MARK: - 生命周期

    func activate(accountId: Int?) {
        if self.accountId != accountId {
            cancelWorkers()
        }
        self.accountId = accountId
        guard let acc = accountId else {
            tasks = []
            return
        }
        var loaded = load(acc)
        // 源文件已不存在的任务不可能再完成，顺手清理；封面路径失效则重做
        loaded.removeAll { task in
            if fm.fileExists(atPath: task.sourcePath) { return false }
            return localSourceURL(uid: task.uid, fallbackPath: nil) == nil
        }
        for i in loaded.indices {
            if let p = loaded[i].posterPath, !fm.fileExists(atPath: p) {
                loaded[i].posterPath = nil
                loaded[i].posterDone = false
            }
        }
        tasks = loaded
        persist()
        start()
    }

    func suspend() {
        cancelWorkers()
        tasks = []
        accountId = nil
    }

    /// 回到前台：网络恢复后把停在重试/等待的任务重新跑起来。
    func resumeFromBackground() {
        guard accountId != nil else { return }
        for i in tasks.indices {
            tasks[i].attempts = 0
            tasks[i].posterAttempts = 0
            tasks[i].lastError = ""
        }
        persist()
        start()
    }

    private func cancelWorkers() {
        mediaWorker?.cancel()
        posterWorker?.cancel()
        mediaWorker = nil
        posterWorker = nil
    }

    private func start() {
        guard accountId != nil else { return }
        if posterWorker == nil && tasks.contains(where: { !$0.posterDone }) {
            posterWorker = Task { @MainActor [weak self] in
                await self?.runPosters()
                self?.posterWorker = nil
                self?.start()
            }
        }
        if mediaWorker == nil && !tasks.isEmpty {
            mediaWorker = Task { @MainActor [weak self] in
                await self?.runMedia()
                self?.mediaWorker = nil
                self?.start()
            }
        }
    }

    // MARK: - 创建分享

    /// 生成公开分享链接；需要处理的素材直接排进后台队列。用户可以立刻去分享，不用等转换/上传。
    /// - Parameter isMember: 会员的云端素材直接引用服务端链接；非会员一律本地转兼容格式后上传。
    func createShare(spot: Spot, isMember: Bool) async throws -> URL {
        var seen = Set<String>()
        var uids: [String] = []
        var mediaList: [[String: Any]] = []
        let items = spot.items
        for (idx, m) in items.enumerated() {
            var uid: String
            if let u = m.uuid?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
                uid = u
            } else if m.id > 0 {
                uid = "m\(m.id)"
            } else {
                uid = "x\(idx)"
            }
            if seen.contains(uid) { uid = "\(uid)-\(idx)" }
            seen.insert(uid)
            uids.append(uid)
            var d: [String: Any] = [
                "uid": uid,
                "kind": m.kind,
                "title": m.title ?? "",
                "shot_at": m.shot_at ?? "",
                "species": SpeciesRules.split(m.species),
                "note": m.note ?? "",
                "duration": m.duration ?? "",
                "star": m.star ?? 0,
            ]
            if let la = m.lat, let ln = m.lng {
                d["lat"] = la
                d["lng"] = ln
            }
            mediaList.append(d)
        }

        var spotDict: [String: Any] = [
            "name": spot.name,
            "note": spot.note ?? "",
            "species": spot.speciesList,
            "kind": spot.kind ?? "",
        ]
        if let la = spot.lat, let ln = spot.lng { spotDict["lat"] = la; spotDict["lng"] = ln }
        if let p = spot.place { spotDict["place"] = p }

        let spotId: Int? = (isMember && spot.id > 0) ? spot.id : nil
        let resp = try await APIClient.shared.createShare(spotId: spotId, spot: spotDict, media: mediaList)
        guard let url = URL(string: resp.url), !resp.url.isEmpty else {
            throw APIError.server("分享链接生成失败，请稍后重试")
        }

        var newTasks: [ShareUploadTask] = []
        for (idx, m) in items.enumerated() {
            let uid = uids[idx]
            let serverEntry = (resp.media ?? []).first { $0.uid == uid }
            let status = serverEntry?.status ?? "ready"
            guard status != "ready" else { continue }
            guard let source = localSourceURL(for: m),
                  fm.fileExists(atPath: source.path) else {
                DebugLog.warn("分享素材缺少本地源文件 uid=\(uid) kind=\(m.kind)")
                continue
            }
            guard !tasks.contains(where: { $0.token == resp.token && $0.uid == uid }),
                  !newTasks.contains(where: { $0.token == resp.token && $0.uid == uid }) else { continue }
            let poster = existingPosterPath(for: m)
            newTasks.append(ShareUploadTask(
                token: resp.token, uid: uid, kind: m.kind,
                sourcePath: source.path, posterPath: poster,
                posterDone: false, posterAttempts: 0,
                attempts: 0, lastError: "",
                createdAt: Date().timeIntervalSince1970))
        }
        if !newTasks.isEmpty {
            tasks.append(contentsOf: newTasks)
            persist()
            start()
        }
        return url
    }

    private func localSourceURL(for m: MediaItem) -> URL? {
        return localSourceURL(uid: m.uuid, fallbackPath: m.localPath)
    }

    private func localSourceURL(uid: String?, fallbackPath: String?) -> URL? {
        if let u = uid?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            if let url = OriginalStore.fileURL(cacheKey: u) { return url }
            if let url = UploadManager.shared.localFileURL(forMedia: u) { return url }
        }
        if let p = fallbackPath, fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        return nil
    }

    /// 队列里的原片可能在上传完成后被搬进 OriginalStore，路径变了也要能找到。
    private func resolveSourcePath(for task: ShareUploadTask) -> String? {
        if fm.fileExists(atPath: task.sourcePath) { return task.sourcePath }
        if let url = localSourceURL(uid: task.uid, fallbackPath: nil), fm.fileExists(atPath: url.path) {
            return url.path
        }
        return nil
    }

    private func existingPosterPath(for m: MediaItem) -> String? {
        if let u = m.uuid, !u.isEmpty, let p = LocalPreview.existingPoster(mediaUuid: u) {
            return p
        }
        if let p = m.localPoster, fm.fileExists(atPath: p) { return p }
        if let u = m.uuid, !u.isEmpty, let url = OriginalStore.fileURL(cacheKey: u), !m.isVideo {
            return url.path
        }
        return nil
    }

    // MARK: - 封面（模糊占位）

    private func runPosters() async {
        guard accountId != nil else { return }
        beginAssertion()
        defer { endAssertion() }
        while !Task.isCancelled, accountId != nil {
            guard let idx = tasks.firstIndex(where: { !$0.posterDone }) else { break }
            let task = tasks[idx]
            do {
                let poster = try await ensurePoster(task: task)
                try await APIClient.shared.uploadSharePoster(token: task.token, uid: task.uid, fileURL: poster.url)
                if let i = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[i].posterDone = true
                    tasks[i].posterPath = poster.path
                    tasks[i].posterAttempts = 0
                    tasks[i].lastError = ""
                    persist()
                }
            } catch is CancellationError {
                return
            } catch {
                if let i = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[i].posterAttempts += 1
                    tasks[i].lastError = error.localizedDescription
                    let permanent = isPermanentShareError(error)
                    if permanent || tasks[i].posterAttempts >= 3 {
                        // 封面失败不阻塞正片上传；只是分享页少一张模糊占位
                        tasks[i].posterDone = true
                        DebugLog.warn("分享封面上传失败 uid=\(task.uid) err=\(error.localizedDescription)")
                    }
                    persist()
                    if permanent { continue }
                }
                let wait = UInt64(min(4, max(1, task.posterAttempts)) * 700_000_000)
                try? await Task.sleep(nanoseconds: wait)
            }
        }
    }

    private func ensurePoster(task: ShareUploadTask) async throws -> (url: URL, path: String) {
        let sourcePath = resolveSourcePath(for: task)
        if let p = task.posterPath, fm.fileExists(atPath: p) {
            // 照片原图直接作为封面源时，转成真正的 JPEG 低清封面
            if p == task.sourcePath || p == sourcePath {
                let dst = posterDir.appendingPathComponent("\(safeName(task.token))_\(safeName(task.uid)).jpg")
                if fm.fileExists(atPath: dst.path) { return (dst, dst.path) }
                try await ShareConversion.makeJPEG(source: URL(fileURLWithPath: p),
                                                   maxPixel: 720, quality: 0.72, destination: dst)
                return (dst, dst.path)
            }
            return (URL(fileURLWithPath: p), p)
        }
        guard let sourcePath else { throw APIError.server("分享素材源文件已丢失") }
        let dst = posterDir.appendingPathComponent("\(safeName(task.token))_\(safeName(task.uid)).jpg")
        if fm.fileExists(atPath: dst.path) {
            return (dst, dst.path)
        }
        let src = URL(fileURLWithPath: sourcePath)
        if task.isVideo {
            try await ShareConversion.makeVideoPoster(source: src, destination: dst)
        } else {
            try await ShareConversion.makeJPEG(source: src, maxPixel: 720, quality: 0.72, destination: dst)
        }
        return (dst, dst.path)
    }

    // MARK: - 兼容格式转换并上传

    private func runMedia() async {
        guard accountId != nil else { return }
        beginAssertion()
        defer { endAssertion() }
        while !Task.isCancelled, accountId != nil {
            guard let task = tasks.first else { break }
            let tmp = renderDir.appendingPathComponent("\(safeName(task.token))_\(safeName(task.uid))")
            let photoDst = tmp.appendingPathExtension("jpg")
            let videoDst = tmp.appendingPathExtension("mp4")
            defer {
                try? fm.removeItem(at: photoDst)
                try? fm.removeItem(at: videoDst)
            }
            do {
                guard let sourcePath = resolveSourcePath(for: task) else {
                    removeTask(task)
                    DebugLog.warn("分享素材源文件已丢失 uid=\(task.uid)")
                    continue
                }
                if sourcePath != task.sourcePath, let i = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[i].sourcePath = sourcePath
                    persist()
                }
                let src = URL(fileURLWithPath: sourcePath)
                if task.isVideo {
                    try await ShareConversion.exportVideo(source: src, destination: videoDst)
                    try await APIClient.shared.uploadShareMedia(token: task.token, uid: task.uid,
                                                               fileURL: videoDst, isVideo: true)
                } else {
                    try await ShareConversion.makeJPEG(source: src, maxPixel: 1920,
                                                       quality: 0.86, destination: photoDst)
                    try await APIClient.shared.uploadShareMedia(token: task.token, uid: task.uid,
                                                               fileURL: photoDst, isVideo: false)
                }
                removeTask(task)
                DebugLog.info("分享素材已就绪 token=\(task.token) uid=\(task.uid) kind=\(task.kind)")
            } catch is CancellationError {
                return
            } catch {
                if let i = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[i].attempts += 1
                    tasks[i].lastError = error.localizedDescription
                    let permanent = isPermanentShareError(error)
                    if permanent || tasks[i].attempts >= 4 {
                        DebugLog.warn("分享素材处理失败 uid=\(task.uid) err=\(error.localizedDescription)")
                        tasks.remove(at: i)
                        persist()
                        continue
                    }
                    persist()
                }
                let wait = UInt64(min(4, max(1, task.attempts)) * 800_000_000)
                try? await Task.sleep(nanoseconds: wait)
            }
        }
    }

    private func removeTask(_ task: ShareUploadTask) {
        tasks.removeAll { $0.id == task.id }
        persist()
    }

    private func isPermanentShareError(_ error: Error) -> Bool {
        guard let e = error as? APIError else { return false }
        switch e {
        case .notFound:
            return true
        case .server(let msg):
            return msg.contains("失效") || msg.contains("无权") || msg.contains("不存在")
        default:
            return false
        }
    }

    private func safeName(_ s: String) -> String {
        String(s.map { ch -> Character in
            (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") ? ch : "_"
        })
    }

    // MARK: - 后台任务保护

    private func beginAssertion() {
        bgAssertions += 1
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "fishspot.share") { [weak self] in
            Task { @MainActor in self?.endAssertion() }
        }
    }

    private func endAssertion() {
        guard bgAssertions > 0 else { return }
        bgAssertions -= 1
        guard bgAssertions == 0 else { return }
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    // MARK: - 落盘

    private func load(_ acc: Int) -> [ShareUploadTask] {
        guard let data = try? Data(contentsOf: manifestURL(acc)) else { return [] }
        return (try? JSONDecoder().decode([ShareUploadTask].self, from: data)) ?? []
    }

    private func persist() {
        guard let acc = accountId else { return }
        guard let data = try? JSONEncoder().encode(tasks) else { return }
        try? data.write(to: manifestURL(acc), options: .atomic)
    }
}

// MARK: - 素材转换

enum ShareConversion {
    static func makeJPEG(source: URL, maxPixel: CGFloat, quality: CGFloat, destination: URL) async throws {
        try await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithURL(source as CFURL, nil) else {
                throw APIError.server("图片无法读取")
            }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                throw APIError.server("图片格式无法转换")
            }
            let image = UIImage(cgImage: cg)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
            let flat = renderer.image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: image.size))
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
            guard let data = flat.jpegData(compressionQuality: quality) else {
                throw APIError.server("图片编码失败")
            }
            try data.write(to: destination, options: .atomic)
        }.value
    }

    static func makeVideoPoster(source: URL, destination: URL) async throws {
        let cg: CGImage = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CGImage, Error>) in
            let asset = AVURLAsset(url: source)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 720, height: 720)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            let time = CMTime(seconds: 0.1, preferredTimescale: 600)
            gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, _, error in
                _ = gen
                if let image {
                    cont.resume(returning: image)
                } else {
                    cont.resume(throwing: error ?? APIError.server("视频封面生成失败"))
                }
            }
        }
        try await Task.detached(priority: .utility) {
            let image = UIImage(cgImage: cg)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
            let flat = renderer.image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: image.size))
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
            guard let data = flat.jpegData(compressionQuality: 0.72) else {
                throw APIError.server("视频封面编码失败")
            }
            try data.write(to: destination, options: .atomic)
        }.value
    }

    /// 本地转成通用兼容格式：H.264 + AAC 的 720p MP4（`+faststart`），服务端无需再转码。
    static func exportVideo(source: URL, destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        let asset = AVURLAsset(url: source)
        let presets = [AVAssetExportPreset1280x720, AVAssetExportPreset960x540,
                       AVAssetExportPresetMediumQuality]
        var lastError: Error?
        for preset in presets {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.outputURL = destination
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = true
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { cont.resume(returning: ()) }
            }
            if session.status == .completed, FileManager.default.fileExists(atPath: destination.path) {
                return
            }
            if session.status == .cancelled { throw CancellationError() }
            lastError = session.error ?? APIError.server("视频转码失败")
            try? FileManager.default.removeItem(at: destination)
        }
        throw lastError ?? APIError.server("视频转码失败")
    }
}
