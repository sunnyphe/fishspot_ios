import SwiftUI

/// 导入队列：从「我的」进来，逐条看素材的传输状态。
///
/// 与导入页的分工：导入页回答「这条认得准不准、归到哪个相册」，
/// 队列回答「这条传完了没有」。所以这里才显示字节百分比。
/// 行首用文件名——相册里的原始名（`IMG_4521.MOV`），跟系统「照片」App 一致。
@MainActor
struct ImportQueueView: View {
    @ObservedObject private var mgr = UploadManager.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summary
                if mgr.tasks.isEmpty { empty } else { list }
                actions
                hint
            }
            .padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("导入队列")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var summary: some View {
        HStack(spacing: 7) {
            if mgr.running {
                ProgressView().scaleEffect(0.65)
                Text("正在上传 · 未完成 \(mgr.pendingCount) 项")
            } else if mgr.pendingCount > 0 {
                Image(systemName: "pause.circle")
                    .foregroundColor(Color(hex: 0xB8781F))
                Text("\(mgr.pendingCount) 项待续传")
            } else {
                Image(systemName: "checkmark.circle")
                    .foregroundColor(Theme.ok)
                Text(doneSummary)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 12.5))
        .foregroundColor(Theme.ink2)
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray")
                .font(.system(size: 26))
                .foregroundColor(Theme.ink2.opacity(0.4))
            Text("队列是空的")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(Theme.ink2)
            Text("在相册页右上角点「导入」，选好的素材会先出现在这里排队上传。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2.opacity(0.8))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private var list: some View {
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

        if mgr.finishedCount > 0 && !mgr.running {
            Button {
                mgr.clearFinished()
            } label: {
                Text("清除已完成记录（\(mgr.finishedCount) 项）")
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

    private var hint: some View {
        Text("关掉页面、退到后台、甚至退出 App 都不会丢任务：素材已复制到本机队列，下次打开自动从断点续传。")
            .font(.system(size: 11.5))
            .foregroundColor(Theme.ink2)
            .lineSpacing(3)
    }

    private var doneSummary: String {
        let ok = mgr.tasks.filter { $0.status == .ok }.count
        let dup = mgr.tasks.filter { $0.status == .duplicate }.count
        let fail = mgr.tasks.filter { $0.status == .failed }.count
        var text = "成功 \(ok) 项"
        if dup > 0 { text += "，重复跳过 \(dup) 项" }
        if fail > 0 { text += "，失败 \(fail) 项" }
        return text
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
