import AVFoundation
import CoreTransferable
import Foundation
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 从相册选中、已经落到临时目录的一项素材。
///
/// 只传文件 URL 不传 `Data`：一条 200MB 的视频如果先读进内存，
/// 选十几条就会直接被系统杀掉；这里全程按文件走，只有分片时才读 4MB。
struct PickedMedia {
    let url: URL
    let ext: String
    let mime: String
    let isVideo: Bool
    let size: Int
    let displayName: String
    /// 导入时按内嵌 GPS 在本地匹配/新建出来的钓点
    var spotUuid: String?
    /// 素材自带的拍摄时间，入队时一起存下来（相册里不等上传就能按时间排序/显示日期）
    var shotAt: Date?
    /// 文件内嵌坐标读不出来，且用户已经确认「照样导入」：
    /// 上传时带 allowNoGps，服务端才会收，并把它归进「无定位照片/视频」
    var noGps: Bool = false
    /// 本地分配的素材 uuid（导入、拍照都先生成，入队/本地入库都沿用它）
    var mediaUuid: String?
    /// 系统相册资源唯一编号（PHAsset.localIdentifier），用于「已导入过」识别
    var sourceAssetId: String?
    /// 素材坐标（WGS-84，来自文件 EXIF 或 PHAsset.location）
    var lat: Double?
    var lng: Double?

    mutating func ensureMediaUuid() {
        if mediaUuid == nil || mediaUuid?.isEmpty == true {
            mediaUuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
    }
}

/// PhotosPicker 的文件级「可传输对象」：拿到的是相册导出的临时文件副本
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            PickedFile(url: try stage(received.file))
        }
        FileRepresentation(importedContentType: .movie) { received in
            PickedFile(url: try stage(received.file))
        }
    }

    /// PhotosPicker 给的 URL 只在导入回调里有效，必须立刻复制到自己的临时目录
    private static func stage(_ src: URL) throws -> URL {
        let ext = src.pathExtension.isEmpty ? "dat" : src.pathExtension
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dst)
        do {
            try FileManager.default.copyItem(at: src, to: dst)
        } catch {
            let data = try Data(contentsOf: src, options: .mappedIfSafe)
            try data.write(to: dst, options: .atomic)
        }
        return dst
    }
}

enum MediaImporter {
    /// 把 PhotosPickerItem 变成可入队的素材；失败返回 nil（比如 iCloud 原片没下载下来）
    ///
    /// `fallbackName` 是拿不到原始文件名时的兜底（「素材 3」）。
    /// 素材名要跟相册里一致（`IMG_4521.MOV`），所以优先顺着 `itemIdentifier`
    /// 回查 PHAsset 的资源名——PhotosPicker 本身不把文件名交出来。
    /// `resolvedName` 是调用方已经查过的文件名（导入页要拿它先做去重），传进来就不用再查一遍。
    static func load(_ item: PhotosPickerItem, fallbackName: String,
                     resolvedName: String? = nil) async -> PickedMedia? {
        let declared = item.supportedContentTypes.first
        let isVideo = declared?.conforms(to: .movie) ?? false

        var staged: URL?
        if let file = try? await item.loadTransferable(type: PickedFile.self) {
            staged = file.url
        }
        if staged == nil, let data = try? await item.loadTransferable(type: Data.self) {
            let ext = declared?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
            if (try? data.write(to: dst, options: .atomic)) != nil { staged = dst }
        }
        guard let url = staged else { return nil }

        let ext = (declared?.preferredFilenameExtension ?? url.pathExtension).lowercased()
        let mime = declared?.preferredMIMEType ?? "application/octet-stream"
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0

        var resolved = resolvedName
        if resolved == nil { resolved = await originalFilename(of: item) }
        let name = resolved ?? fallbackName
        return PickedMedia(url: url, ext: ext, mime: mime, isVideo: isVideo,
                           size: size, displayName: name, spotUuid: nil, shotAt: nil)
    }

    /// 从 PHAsset 导出「当前版本」到临时目录（自定义选择器 / 拍照流程用）。
    ///
    /// 关键：不能用 PHAssetResourceManager 直接拿原始资源——那会绕过用户在系统相册里
    /// 做过的旋转、裁剪、翻转等手动调整，导进来的方向就会和相册里看到的不一致。
    /// - 照片：requestImageDataAndOrientation + version = .current，拿到调整后的图与方向；
    /// - 视频：未调整时仍按文件流导出（保留轨道 preferredTransform，内存占用稳定）；
    ///   有手动调整时用 requestExportSession + version = .current 导出带调整的当前版本。
    static func load(asset: PHAsset, fallbackName: String) async -> PickedMedia? {
        let resources = PHAssetResource.assetResources(for: asset)
        let rawName = resources.first?.originalFilename.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawName.isEmpty ? fallbackName : rawName
        let coord = asset.location?.coordinate

        if asset.mediaType == .video {
            if asset.hasAdjustments,
               let exported = await exportCurrentVideo(asset: asset, preferredExt: (name as NSString).pathExtension.lowercased()) {
                return makePicked(url: exported.url, ext: exported.ext, mime: exported.mime,
                                  isVideo: true, name: name, asset: asset, coord: coord)
            }
            if let video = await loadVideoResource(resources: resources, name: name) {
                return makePicked(url: video.url, ext: video.ext, mime: video.mime,
                                  isVideo: true, name: name, asset: asset, coord: coord)
            }
            // 资源直出不可用时再尝试导出当前版本（比如某些云端/编辑过的资源）
            if let exported = await exportCurrentVideo(asset: asset, preferredExt: (name as NSString).pathExtension.lowercased()) {
                return makePicked(url: exported.url, ext: exported.ext, mime: exported.mime,
                                  isVideo: true, name: name, asset: asset, coord: coord)
            }
            return nil
        }

        // 照片：优先导出当前版本（含相册里的手动旋转/裁剪/翻转）
        if let photo = await loadCurrentPhoto(asset: asset, resources: resources, name: name) {
            return makePicked(url: photo.url, ext: photo.ext, mime: photo.mime,
                              isVideo: false, name: name, asset: asset, coord: coord)
        }
        // 兜底：当前版本导出失败时退回原始资源，至少保证能导入
        if let fallback = await loadPhotoResource(resources: resources, name: name) {
            return makePicked(url: fallback.url, ext: fallback.ext, mime: fallback.mime,
                              isVideo: false, name: name, asset: asset, coord: coord)
        }
        return nil
    }

    private static func makePicked(url: URL, ext: String, mime: String, isVideo: Bool,
                                   name: String, asset: PHAsset,
                                   coord: CLLocationCoordinate2D?) -> PickedMedia? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        var media = PickedMedia(url: url, ext: ext, mime: mime, isVideo: isVideo,
                                size: size, displayName: name, spotUuid: nil,
                                shotAt: asset.creationDate, noGps: false)
        media.sourceAssetId = asset.localIdentifier
        media.lat = coord?.latitude
        media.lng = coord?.longitude
        return media
    }

    // MARK: - 照片

    private static func loadCurrentPhoto(asset: PHAsset, resources: [PHAssetResource],
                                         name: String) async -> (url: URL, ext: String, mime: String)? {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none
        options.isNetworkAccessAllowed = true

        let result: (Data, String?, CGImagePropertyOrientation)? = await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) {
                data, dataUTI, orientation, info in
                let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                let failed = info?[PHImageErrorKey] != nil
                if let data, !data.isEmpty {
                    once.resume((data, dataUTI, orientation))
                    return
                }
                if cancelled || failed {
                    once.resume(nil)
                }
                // 否则可能是 iCloud 下载进度/降级帧，等最终结果
            }
        }
        guard let (rawData, rawUTI, orientation) = result else { return nil }

        var data = rawData
        var uti = rawUTI ?? resources.first(where: {
            $0.type == .photo || $0.type == .fullSizePhoto
        })?.uniformTypeIdentifier ?? "public.jpeg"

        // 极少数格式（如 PNG）没有 EXIF orientation 字段，方向只由回调的 orientation 给出；
        // 这种情况下按方向重新渲染成正常的 JPEG，避免下游读出来方向不对。
        if orientation != .up, !hasExifOrientation(data) {
            if let normalized = normalizeOrientation(data: data, orientation: orientation) {
                data = normalized
                uti = "public.jpeg"
            }
        }

        let declared = UTType(uti)
        var ext = (declared?.preferredFilenameExtension ?? "").lowercased()
        if ext.isEmpty || ext.count > 6 {
            ext = ((name as NSString).pathExtension.lowercased())
        }
        if ext.isEmpty || ext.count > 6 { ext = "jpg" }
        let mime = declared?.preferredMIMEType
            ?? (ext == "jpg" || ext == "jpeg" ? "image/jpeg" : "application/octet-stream")

        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dst)
        do {
            try data.write(to: dst, options: .atomic)
        } catch {
            return nil
        }
        return (dst, ext, mime)
    }

    private static func hasExifOrientation(_ data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return false
        }
        let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return o > 1 && o <= 8
    }

    private static func normalizeOrientation(data: Data, orientation: CGImagePropertyOrientation) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let uiOrientation: UIImage.Orientation
        switch orientation {
        case .up: uiOrientation = .up
        case .upMirrored: uiOrientation = .upMirrored
        case .down: uiOrientation = .down
        case .downMirrored: uiOrientation = .downMirrored
        case .left: uiOrientation = .left
        case .leftMirrored: uiOrientation = .leftMirrored
        case .right: uiOrientation = .right
        case .rightMirrored: uiOrientation = .rightMirrored
        @unknown default: uiOrientation = .up
        }
        let img = UIImage(cgImage: cg, scale: 1, orientation: uiOrientation)
        let swapped: Bool
        switch uiOrientation {
        case .left, .right, .leftMirrored, .rightMirrored: swapped = true
        default: swapped = false
        }
        let outSize = swapped
            ? CGSize(width: cg.height, height: cg.width)
            : CGSize(width: cg.width, height: cg.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: outSize, format: format)
        let out = renderer.image { _ in
            img.draw(in: CGRect(origin: .zero, size: outSize))
        }
        return out.jpegData(compressionQuality: 0.95)
    }

    // MARK: - 视频

    private static func loadVideoResource(resources: [PHAssetResource], name: String)
        async -> (url: URL, ext: String, mime: String)? {
        guard let resource = resources.first(where: { $0.type == .video || $0.type == .fullSizeVideo })
            ?? resources.first else { return nil }
        var ext = (name as NSString).pathExtension.lowercased()
        let declared = UTType(resource.uniformTypeIdentifier)
        if ext.isEmpty || ext.count > 6 {
            ext = (declared?.preferredFilenameExtension ?? "mov").lowercased()
        }
        let mime = declared?.preferredMIMEType
            ?? (ext == "mp4" ? "video/mp4" : "video/quicktime")

        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dst)

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let ok: Bool = await withCheckedContinuation { cont in
            PHAssetResourceManager.default().writeData(
                for: resource, toFile: dst, options: options
            ) { error in
                if error != nil {
                    try? FileManager.default.removeItem(at: dst)
                    cont.resume(returning: false)
                } else {
                    cont.resume(returning: true)
                }
            }
        }
        guard ok else { return nil }
        return (dst, ext, mime)
    }

    private static func loadPhotoResource(resources: [PHAssetResource], name: String)
        async -> (url: URL, ext: String, mime: String)? {
        guard let resource = resources.first(where: { $0.type == .photo || $0.type == .fullSizePhoto })
            ?? resources.first else { return nil }
        let declared = UTType(resource.uniformTypeIdentifier)
        var ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty || ext.count > 6 {
            ext = (declared?.preferredFilenameExtension ?? "jpg").lowercased()
        }
        let mime = declared?.preferredMIMEType ?? "image/jpeg"
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dst)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let ok: Bool = await withCheckedContinuation { cont in
            PHAssetResourceManager.default().writeData(for: resource, toFile: dst, options: options) { error in
                if error != nil {
                    try? FileManager.default.removeItem(at: dst)
                    cont.resume(returning: false)
                } else {
                    cont.resume(returning: true)
                }
            }
        }
        guard ok else { return nil }
        return (dst, ext, mime)
    }

    private static func exportCurrentVideo(asset: PHAsset, preferredExt: String)
        async -> (url: URL, ext: String, mime: String)? {
        let options = PHVideoRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true

        // 先试不重新编码的 Passthrough（快、保持原分辨率），失败再退回最高质量重编码
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            let session: AVAssetExportSession? = await withCheckedContinuation { cont in
                let once = ResumeOnce(cont)
                PHImageManager.default().requestExportSession(
                    forVideo: asset, options: options, exportPreset: preset
                ) { session, _ in
                    once.resume(session)
                }
            }
            guard let session else { continue }

            let preferred: AVFileType = (preferredExt == "mp4") ? .mp4 : .mov
            let chosen: AVFileType
            if session.supportedFileTypes.contains(preferred) {
                chosen = preferred
            } else if session.supportedFileTypes.contains(.mov) {
                chosen = .mov
            } else if session.supportedFileTypes.contains(.mp4) {
                chosen = .mp4
            } else if let first = session.supportedFileTypes.first {
                chosen = first
            } else {
                continue
            }
            let ext = (chosen == .mp4) ? "mp4" : "mov"
            let mime = (chosen == .mp4) ? "video/mp4" : "video/quicktime"
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: dst)

            session.outputURL = dst
            session.outputFileType = chosen
            session.shouldOptimizeForNetworkUse = true
            let ok: Bool = await withCheckedContinuation { cont in
                let once = ResumeOnce(cont)
                session.exportAsynchronously {
                    once.resume(session.status == .completed)
                }
            }
            if ok, FileManager.default.fileExists(atPath: dst.path) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path)
                let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                if size > 0 { return (dst, ext, mime) }
            }
            try? FileManager.default.removeItem(at: dst)
        }
        return nil
    }

    private final class ResumeOnce<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let cont: CheckedContinuation<T, Never>

        init(_ cont: CheckedContinuation<T, Never>) {
            self.cont = cont
        }

        func resume(_ value: T) {
            lock.lock()
            if done {
                lock.unlock()
                return
            }
            done = true
            lock.unlock()
            cont.resume(returning: value)
        }
    }

    /// 只取原始文件名，不导出数据（做去重 / 已有判断用）
    static func originalFilename(of asset: PHAsset) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let raw = PHAssetResource.assetResources(for: asset).first?.originalFilename
                let name = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                cont.resume(returning: name.isEmpty ? nil : name)
            }
        }
    }

    /// 文件名归一化：去掉路径、去掉扩展名、转小写。
    /// 用于「系统相册里这个文件是否已经在 App 里了」的兜底匹配。
    static func plainName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            s = String(s[..<cut])
        }
        if s.contains("://"), let u = URL(string: s) {
            s = u.lastPathComponent
        } else {
            s = (s as NSString).lastPathComponent
        }
        if let dot = s.lastIndex(of: ".") {
            let ext = s[s.index(after: dot)...]
            if (2...5).contains(ext.count), ext.allSatisfy({ $0.isLetter }) {
                let stem = String(s[..<dot])
                if !stem.isEmpty { s = stem }
            }
        }
        return s.lowercased()
    }

    /// 生成一条素材的 uuid（小写无连字符，与服务端口径一致）
    static func newMediaUuid() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// 相册里的原始文件名。没授权读相册或查不到资源时返回 nil，交给调用方兜底。
    /// PHAsset 查询是同步的，放到后台队列，避免选十几条时卡住主线程。
    static func originalFilename(of item: PhotosPickerItem) async -> String? {
        guard let identifier = item.itemIdentifier else { return nil }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                guard let asset = assets.firstObject else {
                    cont.resume(returning: nil)
                    return
                }
                let raw = PHAssetResource.assetResources(for: asset).first?.originalFilename
                let name = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                cont.resume(returning: name.isEmpty ? nil : name)
            }
        }
    }
}
