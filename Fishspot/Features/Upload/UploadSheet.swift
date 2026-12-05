import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 单条上传任务。网页端是「分片 + 断点续传 + 多并发」，iOS 这边简化为逐条串行，
/// 换来的是每条都有独立状态：等待 / 上传中（带进度）/ 完成归入哪个钓点 / 重复跳过 / 失败原因。
struct UploadEntry: Identifiable {
    enum Status {
        case waiting, uploading, ok, duplicate, failed
    }

    let id = UUID()
    let name: String
    let displayName: String
    let size: Int
    let data: Data
    let mime: String
    let isVideo: Bool

    var status: Status = .waiting
    var progress: Double = 0
    var message: String = ""
    var spotName: String = ""
}

struct UploadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selection: [PhotosPickerItem] = []
    @State private var entries: [UploadEntry] = []
    @State private var loading = false
    @State private var uploading = false
    @State private var species = ""
    @State private var note = ""

    private var done: Int {
        entries.filter { $0.status == .ok || $0.status == .duplicate || $0.status == .failed }.count
    }

    private var okCount: Int { entries.filter { $0.status == .ok }.count }
    private var dupCount: Int { entries.filter { $0.status == .duplicate }.count }
    private var failCount: Int { entries.filter { $0.status == .failed }.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    picker
                    if !entries.isEmpty { list }
                    if !uploading { fields }
                    summary
                    if !uploading { submit }
                    hint
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("上传鱼获")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(uploading ? "后台进行" : "关闭") { dismiss() }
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
                Text(entries.isEmpty ? "选择照片或视频" : "继续添加（已选 \(entries.count) 项）")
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
        .disabled(uploading)
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach($entries) { $entry in
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(iconColor(entry.status).opacity(0.14))
                            .frame(width: 26, height: 26)
                        icon(entry.status)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(entry.displayName)
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.ink)
                                .lineLimit(1)
                            Text(fmtSize(entry.size))
                                .font(.system(size: 10.5))
                                .foregroundColor(Theme.ink2)
                            Spacer(minLength: 2)
                            Text(statusText(entry))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(statusColor(entry.status))
                        }
                        progressBar(entry)
                        if !entry.message.isEmpty {
                            Text(entry.message)
                                .font(.system(size: 10.5))
                                .foregroundColor(statusColor(entry.status))
                                .lineLimit(2)
                        }
                        if !entry.spotName.isEmpty {
                            Text("已归入「\(entry.spotName)」")
                                .font(.system(size: 10.5))
                                .foregroundColor(Theme.ok)
                                .lineLimit(1)
                        }
                    }

                    if !uploading {
                        Button {
                            entries.removeAll { $0.id == entry.id }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(Theme.ink2.opacity(0.6))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                if entry.id != entries.last?.id {
                    Divider().overlay(Theme.line)
                }
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func progressBar(_ entry: UploadEntry) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.line.opacity(0.7))
                Capsule()
                    .fill(statusColor(entry.status).opacity(0.75))
                    .frame(width: max(0, geo.size.width * widthRatio(entry)))
            }
        }
        .frame(height: 3)
    }

    private func widthRatio(_ entry: UploadEntry) -> Double {
        switch entry.status {
        case .ok, .duplicate, .failed: return 1
        case .uploading: return entry.progress
        case .waiting: return 0
        }
    }

    private func icon(_ status: UploadEntry.Status) -> some View {
        Group {
            switch status {
            case .waiting:
                Image(systemName: "clock").font(.system(size: 11))
            case .uploading:
                ProgressView().scaleEffect(0.55)
            case .ok:
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
            case .duplicate:
                Image(systemName: "equal").font(.system(size: 11, weight: .bold))
            case .failed:
                Image(systemName: "exclamationmark").font(.system(size: 11, weight: .bold))
            }
        }
        .foregroundColor(iconColor(status))
    }

    private func iconColor(_ status: UploadEntry.Status) -> Color {
        switch status {
        case .waiting: return Theme.ink2
        case .uploading: return Theme.primary
        case .ok: return Theme.ok
        case .duplicate: return Color(hex: 0x8A6414)
        case .failed: return Theme.danger
        }
    }

    private func statusColor(_ status: UploadEntry.Status) -> Color {
        switch status {
        case .waiting: return Theme.ink2
        case .uploading: return Theme.primary
        case .ok: return Theme.ok
        case .duplicate: return Color(hex: 0x8A6414)
        case .failed: return Theme.danger
        }
    }

    private func statusText(_ entry: UploadEntry) -> String {
        switch entry.status {
        case .waiting: return "等待"
        case .uploading: return "\(Int(entry.progress * 100))%"
        case .ok: return "完成"
        case .duplicate: return "已存在"
        case .failed: return "失败"
        }
    }

    private var fields: some View {
        VStack(spacing: 10) {
            TextField("鱼种（可选，应用于本批，如：鲫鱼）", text: $species)
                .fsField()
            TextField("备注（可选，如：连发四口）", text: $note)
                .fsField()
        }
    }

    @ViewBuilder
    private var summary: some View {
        if !entries.isEmpty && (uploading || done > 0) {
            Text(uploading
                 ? "已完成 \(done)/\(entries.count) 项 · \(progressPercent)%"
                 : "成功 \(okCount) 项" + (dupCount > 0 ? "，重复跳过 \(dupCount) 项" : "") + (failCount > 0 ? "，失败 \(failCount) 项" : ""))
                .font(.system(size: 12))
                .foregroundColor(Theme.ink2)
        }
    }

    private var progressPercent: Int {
        guard !entries.isEmpty else { return 0 }
        let sum = entries.reduce(0.0) { $0 + ($1.status == .waiting ? 0 : (widthRatio($1))) }
        return Int((sum / Double(entries.count) * 100).rounded())
    }

    private var submit: some View {
        Button {
            Task { await uploadAll() }
        } label: {
            HStack(spacing: 6) {
                if loading || uploading {
                    ProgressView().tint(.white).scaleEffect(0.8)
                }
                Text(uploading ? "上传中…" : (loading ? "读取素材…" : "上传 \(entries.count) 项"))
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(entries.isEmpty ? Theme.primary.opacity(0.5) : Theme.primary)
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .disabled(entries.isEmpty || loading || uploading)
    }

    private var hint: some View {
        Text("钓点由照片/视频自带的定位信息自动生成：同一处素材会归入同一个相册。没有定位信息的素材上传后不会出现，请先在相机里开启定位。")
            .font(.system(size: 11.5))
            .foregroundColor(Theme.ink2)
            .lineSpacing(3)
    }

    // MARK: - 动作

    private func load(_ picked: [PhotosPickerItem]) async {
        guard !picked.isEmpty else { return }
        loading = true
        defer { loading = false }
        var added: [UploadEntry] = []
        for item in picked {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first
            let isVideo = type?.conforms(to: .movie) ?? false
            let ext = type?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
            let mime = type?.preferredMIMEType ?? (isVideo ? "video/quicktime" : "image/jpeg")
            let name = UUID().uuidString.prefix(8) + "." + ext
            added.append(UploadEntry(
                name: String(name),
                displayName: "\(isVideo ? "视频" : "照片") \(entries.count + added.count + 1)",
                size: data.count,
                data: data,
                mime: mime,
                isVideo: isVideo
            ))
        }
        entries.append(contentsOf: added)
        selection = []
    }

    private func uploadAll() async {
        guard !entries.isEmpty else { return }
        uploading = true
        var ok = 0
        defer {
            uploading = false
            Task { await app.loadSpots() }
            if ok > 0 { app.showToast("上传完成 \(ok) 项") }
        }

        let sp = species.trimmingCharacters(in: .whitespaces)
        let nt = note.trimmingCharacters(in: .whitespaces)

        for i in entries.indices {
            if entries[i].status == .ok { ok += 1; continue }
            entries[i].status = .uploading
            entries[i].progress = 0
            entries[i].message = ""

            let item = entries[i]
            do {
                let resp = try await APIClient.shared.upload(
                    file: (name: item.name, data: item.data, mime: item.mime),
                    species: sp,
                    note: nt
                ) { p in
                    Task { @MainActor in
                        if let idx = entries.firstIndex(where: { $0.id == item.id }) {
                            entries[idx].progress = p
                        }
                    }
                }
                let r = resp.results.first
                if let idx = entries.firstIndex(where: { $0.id == item.id }) {
                    if r?.ok == true {
                        entries[idx].status = .ok
                        entries[idx].progress = 1
                        entries[idx].spotName = r?.spotName ?? ""
                        ok += 1
                    } else if r?.duplicate == true {
                        entries[idx].status = .duplicate
                        entries[idx].progress = 1
                        entries[idx].message = r?.error ?? "该素材之前已上传过，已跳过"
                    } else {
                        entries[idx].status = .failed
                        entries[idx].progress = 1
                        entries[idx].message = r?.error ?? "上传失败"
                    }
                }
            } catch {
                if let idx = entries.firstIndex(where: { $0.id == item.id }) {
                    entries[idx].status = .failed
                    entries[idx].progress = 1
                    entries[idx].message = error.localizedDescription
                }
            }
        }

        if ok > 0 {
            species = ""
            note = ""
            try? await Task.sleep(nanoseconds: 400_000_000)
            entries.removeAll { $0.status == .ok }
        }
    }

    private func fmtSize(_ n: Int) -> String {
        if n >= 1024 * 1024 { return String(format: "%.1f MB", Double(n) / 1024 / 1024) }
        return String(format: "%.0f KB", Double(n) / 1024)
    }
}
