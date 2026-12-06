import CoreTransferable
import Foundation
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
    static func load(_ item: PhotosPickerItem, displayName: String) async -> PickedMedia? {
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

        return PickedMedia(url: url, ext: ext, mime: mime, isVideo: isVideo,
                           size: size, displayName: displayName, spotUuid: nil, shotAt: nil)
    }
}
