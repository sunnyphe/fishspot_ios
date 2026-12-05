import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct UploadItem: Identifiable {
    let id = UUID()
    let name: String
    let data: Data
    let mime: String
    let isVideo: Bool
}

struct UploadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selection: [PhotosPickerItem] = []
    @State private var items: [UploadItem] = []
    @State private var loading = false
    @State private var uploading = false
    @State private var message = ""
    @State private var species = ""
    @State private var note = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    picker
                    if !items.isEmpty { previews }
                    fields
                    if !message.isEmpty {
                        Text(message)
                            .font(.system(size: 12.5))
                            .foregroundColor(message.hasPrefix("上传成功") ? Theme.ok : Theme.danger)
                    }
                    submit
                    hint
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("上传鱼获")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                        .foregroundColor(Theme.primary)
                }
            }
        }
        .onChange(of: selection) { newValue in
            Task { await load(newValue) }
        }
    }

    private var picker: some View {
        PhotosPicker(
            selection: $selection,
            maxSelectionCount: 20,
            matching: .any(of: [.images, .videos]),
            photoLibrary: .shared()
        ) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 16))
                Text(items.isEmpty ? "选择照片或视频" : "重新选择（已选 \(items.count) 项）")
                    .font(.system(size: 14, weight: .medium))
            }
            .foregroundColor(Theme.primaryDark)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Theme.chipBg)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        }
    }

    private var previews: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    ZStack {
                        if let img = UIImage(data: item.data), !item.isVideo {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Theme.ink.opacity(0.8)
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 20))
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: 66, height: 66)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .frame(height: 70)
    }

    private var fields: some View {
        VStack(spacing: 10) {
            TextField("鱼种（可选，如：鲈鱼）", text: $species)
                .fsField()
            TextField("备注（可选）", text: $note)
                .fsField()
        }
    }

    private var submit: some View {
        Button {
            Task { await upload() }
        } label: {
            HStack(spacing: 6) {
                if loading || uploading {
                    ProgressView().tint(.white).scaleEffect(0.8)
                }
                Text(uploading ? "上传中…" : (loading ? "读取素材…" : "上传 \(items.count) 项"))
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(items.isEmpty ? Theme.primary.opacity(0.5) : Theme.primary)
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .disabled(items.isEmpty || loading || uploading)
    }

    private var hint: some View {
        Text("钓点由照片/视频自带的定位信息自动生成：同一处素材会归入同一个相册。没有定位信息的素材上传后不会出现，请先在相机里开启定位。")
            .font(.system(size: 11.5))
            .foregroundColor(Theme.ink2)
            .lineSpacing(3)
    }

    private func load(_ picked: [PhotosPickerItem]) async {
        guard !picked.isEmpty else { return }
        loading = true
        defer { loading = false }
        var loaded: [UploadItem] = []
        for item in picked {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first
            let isVideo = type?.conforms(to: .movie) ?? false
            let ext = type?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
            let mime = type?.preferredMIMEType ?? (isVideo ? "video/quicktime" : "image/jpeg")
            let name = UUID().uuidString.prefix(8) + "." + ext
            loaded.append(UploadItem(name: String(name), data: data, mime: mime, isVideo: isVideo))
        }
        items = loaded
        message = ""
    }

    private func upload() async {
        guard !items.isEmpty else { return }
        uploading = true
        message = ""
        defer { uploading = false }
        do {
            let resp = try await APIClient.shared.upload(
                files: items.map { ($0.name, $0.data, $0.mime) },
                species: species.trimmingCharacters(in: .whitespaces),
                note: note.trimmingCharacters(in: .whitespaces)
            )
            let ok = resp.results.filter { $0.ok == true }.count
            let failed = resp.results.count - ok
            if ok > 0 {
                message = "上传成功 \(ok) 项" + (failed > 0 ? "，失败 \(failed) 项" : "")
                items = []
                selection = []
                species = ""
                note = ""
                await app.loadSpots()
            } else {
                let reason = resp.results.compactMap { $0.error }.first ?? "素材可能没有定位信息"
                message = "上传失败：\(reason)"
            }
        } catch {
            message = "上传失败：\(error.localizedDescription)"
        }
    }
}
