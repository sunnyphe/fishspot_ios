import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 意见反馈附件文件的临时副本（PhotosPicker 给出的文件在离开 picker 后可能失效）
private struct FeedbackImageFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            FeedbackImageFile(url: try Self.copyToTemp(received.file, fallbackExt: "jpg"))
        }
    }
    static func copyToTemp(_ source: URL, fallbackExt: String) throws -> URL {
        let ext = source.pathExtension.lowercased()
        let useExt = ext.isEmpty ? fallbackExt : ext
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-fb-\(UUID().uuidString).\(useExt)")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }
}

private struct FeedbackVideoFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            FeedbackVideoFile(url: try FeedbackImageFile.copyToTemp(received.file, fallbackExt: "mov"))
        }
    }
}

private struct FeedbackAttachment: Identifiable {
    let id = UUID()
    let url: URL
    let fileName: String
    let isVideo: Bool
    let preview: UIImage?
}

/// 「关于 → 意见反馈」：文字 + 联系方式 + 最多 5 个图片/视频附件
struct FeedbackView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var content = ""
    @State private var contact = ""
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var attachments: [FeedbackAttachment] = []
    @State private var loadingAttachments = false
    @State private var submitting = false
    @State private var errorText = ""
    @State private var sent = false

    private let maxAttachments = 5

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("意见内容")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Theme.ink)
                        ZStack(alignment: .topLeading) {
                            if content.isEmpty {
                                Text("请描述你遇到的问题或建议…")
                                    .font(.system(size: 14))
                                    .foregroundColor(Theme.ink2.opacity(0.55))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 14)
                            }
                            TextEditor(text: $content)
                                .font(.system(size: 14))
                                .foregroundColor(Theme.ink)
                                .scrollContentBackground(.hidden)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(minHeight: 170)
                        }
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .onChange(of: content) { value in
                            if value.count > 2000 { content = String(value.prefix(2000)) }
                        }
                        Text("\(content.count) / 2000")
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.ink2.opacity(0.65))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("联系方式（选填）")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Theme.ink)
                        TextField("手机号或邮箱", text: $contact)
                            .font(.system(size: 14))
                            .foregroundColor(Theme.ink)
                            .padding(.horizontal, 12)
                            .frame(height: 46)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .onChange(of: contact) { value in
                                if value.count > 200 { contact = String(value.prefix(200)) }
                            }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("图片 / 视频")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(Theme.ink)
                            Spacer()
                            Text("\(attachments.count) / \(maxAttachments)")
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.ink2.opacity(0.7))
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(attachments) { att in
                                    attachmentTile(att)
                                }
                                if attachments.count < maxAttachments {
                                    PhotosPicker(selection: $pickerItems,
                                                 maxSelectionCount: maxAttachments - attachments.count,
                                                 matching: .any(of: [.images, .videos]),
                                                 photoLibrary: .shared()) {
                                        VStack(spacing: 6) {
                                            if loadingAttachments {
                                                ProgressView().tint(Theme.primary)
                                            } else {
                                                Image(systemName: "plus")
                                                    .font(.system(size: 18, weight: .medium))
                                                    .foregroundColor(Theme.primary)
                                            }
                                            Text("添加")
                                                .font(.system(size: 11))
                                                .foregroundColor(Theme.ink2)
                                        }
                                        .frame(width: 74, height: 74)
                                        .background(Color.white)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(Theme.primary.opacity(0.45),
                                                        style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                        )
                                    }
                                    .disabled(loadingAttachments || submitting)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    if !errorText.isEmpty {
                        Text(errorText)
                            .font(.system(size: 12.5))
                            .foregroundColor(Theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        submit()
                    } label: {
                        HStack(spacing: 6) {
                            if submitting { ProgressView().tint(.white) }
                            Text(submitting ? "提交中…" : "提交反馈")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background((content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || submitting)
                                    ? Theme.primary.opacity(0.45) : Theme.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || submitting)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("意见反馈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.ink2)
                        .disabled(submitting)
                }
            }
            .onChange(of: pickerItems) { items in
                guard !items.isEmpty else { return }
                Task { await loadAttachments(items) }
            }
            .alert("提交成功", isPresented: $sent) {
                Button("好的") { dismiss() }
            } message: {
                Text("感谢你的反馈，我们已收到。")
            }
            .onDisappear {
                for att in attachments {
                    try? FileManager.default.removeItem(at: att.url)
                }
            }
        }
    }

    private func attachmentTile(_ att: FeedbackAttachment) -> some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let img = att.preview {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Color(hex: 0xF4E7D8)
                        Image(systemName: att.isVideo ? "video.fill" : "photo")
                            .font(.system(size: 22))
                            .foregroundColor(Theme.primary)
                    }
                }
            }
            .frame(width: 74, height: 74)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if att.isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.white.opacity(0.92))
                    .padding(5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }

            Button {
                removeAttachment(att.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.white)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
            .buttonStyle(.plain)
            .padding(3)
            .disabled(submitting)
        }
        .frame(width: 74, height: 74)
    }

    private func removeAttachment(_ id: UUID) {
        if let idx = attachments.firstIndex(where: { $0.id == id }) {
            let att = attachments.remove(at: idx)
            try? FileManager.default.removeItem(at: att.url)
        }
    }

    @MainActor
    private func loadAttachments(_ items: [PhotosPickerItem]) async {
        loadingAttachments = true
        defer {
            loadingAttachments = false
            pickerItems = []
        }
        let room = max(0, maxAttachments - attachments.count)
        for item in items.prefix(room) {
            let isVideo = item.supportedContentTypes.contains {
                $0.conforms(to: .movie) || $0.conforms(to: .video)
            }
            var loaded: FeedbackAttachment?
            if isVideo {
                if let file = try? await item.loadTransferable(type: FeedbackVideoFile.self) {
                    let name = file.url.lastPathComponent
                    loaded = FeedbackAttachment(url: file.url, fileName: name,
                                                isVideo: true, preview: nil)
                }
            } else if let file = try? await item.loadTransferable(type: FeedbackImageFile.self) {
                let name = file.url.lastPathComponent
                loaded = FeedbackAttachment(url: file.url, fileName: name,
                                            isVideo: false, preview: Self.thumbnail(file.url))
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("fs-fb-\(UUID().uuidString).jpg")
                if (try? data.write(to: url)) != nil {
                    loaded = FeedbackAttachment(url: url, fileName: url.lastPathComponent,
                                                isVideo: false, preview: UIImage(data: data))
                }
            }
            if let loaded {
                attachments.append(loaded)
            } else {
                errorText = "有附件读取失败，请重试或换一个文件"
            }
        }
    }

    nonisolated private static func thumbnail(_ url: URL) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    private func submit() {
        errorText = ""
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !submitting else { return }
        guard attachments.count <= maxAttachments else {
            errorText = "最多添加 5 个图片或视频"
            return
        }
        let files = attachments.map {
            APIClient.FeedbackFile(url: $0.url,
                                   fileName: $0.fileName,
                                   mimeType: Self.mimeType(for: $0.url))
        }
        submitting = true
        Task { @MainActor in
            do {
                _ = try await APIClient.shared.submitFeedback(content: text,
                                                              contact: contact,
                                                              files: files)
                submitting = false
                sent = true
            } catch {
                submitting = false
                errorText = "提交失败：\(error.localizedDescription)"
            }
        }
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "heic", "heif": return "image/heic"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        default: return "application/octet-stream"
        }
    }
}
