import CoreTransferable
import Foundation
import Photos
import PhotosUI
import SwiftUI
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

    /// 直接从 PHAsset 导出原片到临时目录（自定义选择器 / 拍照流程用）：
    /// 走 PHAssetResourceManager 边下边写文件，iCloud 素材也不会整段读进内存。
    static func load(asset: PHAsset, fallbackName: String) async -> PickedMedia? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .photo || $0.type == .video })
            ?? resources.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo })
            ?? resources.first else { return nil }

        let rawName = resource.originalFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? fallbackName : rawName
        var isVideo = asset.mediaType == .video
        if resource.type == .video || resource.type == .fullSizeVideo { isVideo = true }

        let declared = UTType(resource.uniformTypeIdentifier)
        var ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty || ext.count > 6 {
            ext = (declared?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")).lowercased()
        }
        let mime = declared?.preferredMIMEType ?? (isVideo ? "video/quicktime" : "image/jpeg")

        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-pick-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dst)
        guard FileManager.default.createFile(atPath: dst.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: dst) else { return nil }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let ok: Bool = await withCheckedContinuation { cont in
            PHAssetResourceManager.default().requestData(
                for: resource, options: options,
                dataReceivedHandler: { data in
                    try? handle.write(contentsOf: data)
                },
                completionHandler: { error in
                    try? handle.close()
                    if error != nil {
                        try? FileManager.default.removeItem(at: dst)
                        cont.resume(returning: false)
                    } else {
                        cont.resume(returning: true)
                    }
                })
        }
        guard ok else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: dst)
            return nil
        }
        let coord = asset.location?.coordinate
        var media = PickedMedia(url: dst, ext: ext, mime: mime, isVideo: isVideo,
                                size: size, displayName: name, spotUuid: nil,
                                shotAt: asset.creationDate, noGps: false)
        media.sourceAssetId = asset.localIdentifier
        media.lat = coord?.latitude
        media.lng = coord?.longitude
        return media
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
