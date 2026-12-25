import SwiftUI

/// 同步队列：从「我的」进来，看所有正在跑的上传与下载。
///
/// 上传任务由 `UploadManager` 持久化（断点续传），下载任务由 `TransferCenter`
/// 记录（原图 / 原片 / 视频 720p，一次性任务）。两者放在同一页，
/// 用户不用再猜「刚才点的原图到底在不在下」。
@MainActor
struct ImportQueueView: View {
    @ObservedObject private var mgr = UploadManager.shared
    @ObservedObject private var transfers = TransferCenter.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summary
                if mgr.tasks.isEmpty && transfers.downloads.isEmpty {
                    empty
                } else {
                    if !transfers.downloads.isEmpty { downloadSection }
                    if !mgr.tasks.isEmpty { uploadSection }
                }
                actions
            }
            .padding(16)
            // 底部标签栏是覆盖在页面之上的固定层，必须预留高度，否则队列很长时
            // 「清除已完成记录」会滚到标签栏下面被遮住。
            .padding(.bottom, ClassicTabBar.contentHeight + 16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("同步队列")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 概览

    private var summary: some View {
        HStack(spacing: 7) {
            if mgr.running || transfers.activeCount > 0 {
                ProgressView().scaleEffect(0.65)
                Text(summaryText)
            } else if mgr.pendingCount > 0 {
                Image(systemName: "pause.circle")
                    .foregroundColor(Color(hex: 0xB8781F))
                Text(summaryText)
            } else {
                Image(systemName: "checkmark.circle")
                    .foregroundColor(Theme.ok)
                Text(summaryText)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5))
        .foregroundColor(Theme.ink2)
    }

    private var summaryText: String {
        var parts: [String] = []
        if mgr.running {
            parts.append("正在上传 · 未完成 \(mgr.pendingCount) 项")
        } else if mgr.pendingCount > 0 {
            parts.append("\(mgr.pendingCount) 项待续传")
        }
        if transfers.activeCount > 0 {
            parts.append("正在下载 \(transfers.activeCount) 项")
        }
        return parts.isEmpty ? doneSummary : parts.joined(separator: " · ")
    }

    private var doneSummary: String {
        let ok = mgr.tasks.filter { $0.status == .ok }.count
        let dup = mgr.tasks.filter { $0.status == .duplicate }.count
        let fail = mgr.tasks.filter { $0.status == .failed }.count
        var parts = ["上传成功 \(ok) 项"]
        if dup > 0 { parts.append("重复跳过 \(dup) 项") }
        if fail > 0 { parts.append("失败 \(fail) 项") }
        if transfers.finishedCount > 0 {
            parts.append("下载完成 \(transfers.downloads.filter { $0.status == .ok }.count) 项")
        }
        return parts.joined(separator: "，")
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.up.arrow.down.circle")
                .font(.system(size: 26))
                .foregroundColor(Theme.ink2.opacity(0.4))
            Text("队列是空的")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(Theme.ink2)
            Text("上传素材、加载原图或视频 720p，任务都会出现在这里。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2.opacity(0.8))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    // MARK: - 下载

    private var downloadSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("下载", count: transfers.downloads.count, icon: "arrow.down.circle")
            VStack(spacing: 0) {
                ForEach(transfers.downloads) { task in
                    DownloadRow(task: task) { transfers.cancel(task.id) }
                    if task.id != transfers.downloads.last?.id {
                        Divider().overlay(Theme.line)
                    }
                }
            }
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - 上传

    private var uploadSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("上传", count: mgr.tasks.count, icon: "arrow.up.circle")
            VStack(spacing: 0) {
                ForEach(mgr.tasks) { task in
                    UploadRow(task: task) { mgr.cancel(task.id) }
                    if task.id != mgr.tasks.last?.id {
                        Divider().overlay(Theme.line)
                    }
                }
            }
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func sectionHeader(_ title: String, count: Int, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(title)
                .font(.system(size: 12, weight: .semibold))
            Text("\(count)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.ink2)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Theme.chipBg)
                .clipShape(Capsule())
            Spacer(minLength: 0)
        }
        .foregroundColor(Theme.primaryDark)
        .padding(.horizontal, 2)
    }

    // MARK: - 操作

    @ViewBuilder
    private var actions: some View {
        if mgr.pendingCount > 0 && !mgr.running {
            Button {
                mgr.retryAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                    Text("继续上传（\(mgr.pendingCount) 项）")
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Theme.primary)
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }

        let finished = mgr.finishedCount + transfers.finishedCount
        if finished > 0 {
            Button {
                mgr.clearFinished()
                transfers.clearFinished()
            } label: {
                Text("清除已完成记录（\(finished) 项）")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.ink2)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Theme.line, lineWidth: 1)
                    )
            }
        }
    }
}

/// 下载队列里的一条：名字 + 类型 + 进度条/原因
struct DownloadRow: View {
    let task: TransferCenter.DownloadTask
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.14))
                    .frame(width: 26, height: 26)
                icon
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.title)
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(task.detail)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ink2)
                    Spacer(minLength: 2)
                    Text(task.statusText)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(tint)
                }

                if task.status == .downloading && task.progress < 0 {
                    ProgressView()
                        .scaleEffect(x: 1, y: 0.55)
                        .frame(height: 3)
                } else {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.line.opacity(0.7))
                            Capsule()
                                .fill(tint.opacity(0.75))
                                .frame(width: max(0, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 3)
                }

                if !task.message.isEmpty {
                    Text(task.message)
                        .font(.system(size: 10.5))
                        .foregroundColor(tint)
                        .lineLimit(2)
                }
            }

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.ink2.opacity(0.6))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var ratio: Double {
        switch task.status {
        case .ok: return 1
        case .failed: return 0
        case .downloading: return max(0.02, min(1, task.progress))
        }
    }

    private var tint: Color {
        switch task.status {
        case .downloading: return Theme.primary
        case .ok: return Theme.ok
        case .failed: return Theme.danger
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch task.status {
        case .downloading:
            Image(systemName: "arrow.down")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(tint)
        case .ok:
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(tint)
        case .failed:
            Image(systemName: "exclamationmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(tint)
        }
    }
}

/// 队列里的一条任务：状态图标 + 文件名 + 进度条 + 原因
struct UploadRow: View {
    let task: UploadTask
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.14))
                    .frame(width: 26, height: 26)
                icon
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.displayName)
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(sizeText)
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ink2)
                    Spacer(minLength: 2)
                    Text(task.statusText)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(tint)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.line.opacity(0.7))
                        Capsule()
                            .fill(tint.opacity(0.75))
                            .frame(width: max(0, geo.size.width * ratio))
                    }
                }
                .frame(height: 3)

                if !task.message.isEmpty {
                    Text(task.message)
                        .font(.system(size: 10.5))
                        .foregroundColor(tint)
                        .lineLimit(2)
                }
                if !task.spotName.isEmpty {
                    Text("已归入「\(task.spotName)」")
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ok)
                        .lineLimit(1)
                }
            }

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Theme.ink2.opacity(0.6))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var ratio: Double {
        if task.status.isFinished { return 1 }
        if task.status == .queued { return 0 }
        return max(0.02, min(1, task.progress))
    }

    private var tint: Color {
        switch task.status {
        case .queued: return Theme.ink2
        case .uploading, .processing: return Theme.primary
        case .waiting: return Color(hex: 0xB8781F)
        case .ok: return Theme.ok
        case .duplicate: return Color(hex: 0x8A6414)
        case .failed: return Theme.danger
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch task.status {
        case .queued:
            Image(systemName: "clock").font(.system(size: 11)).foregroundColor(tint)
        case .uploading, .processing:
            ProgressView().scaleEffect(0.55)
        case .waiting:
            Image(systemName: "pause").font(.system(size: 10, weight: .bold)).foregroundColor(tint)
        case .ok:
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundColor(tint)
        case .duplicate:
            Image(systemName: "equal").font(.system(size: 11, weight: .bold)).foregroundColor(tint)
        case .failed:
            Image(systemName: "exclamationmark").font(.system(size: 11, weight: .bold)).foregroundColor(tint)
        }
    }

    private var sizeText: String {
        if task.size >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(task.size) / 1024 / 1024)
        }
        return String(format: "%.0f KB", Double(task.size) / 1024)
    }
}
