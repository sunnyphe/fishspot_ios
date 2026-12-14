import SwiftUI

/// 「我的 → 本地缓存」：把 App 沙盒里的媒体分三类摊开——
/// 原图 / 原片档案、兼容预览（列表小图 + 720p 视频）、还没传完的队列原片。
///
/// 这里只做「看 + 清」：清理不会影响服务器上的素材，之后预览需要时会重新下载。
@MainActor
struct LocalCacheView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var uploads = UploadManager.shared

    @State private var originals = MediaCacheUsage()
    @State private var previews = MediaCacheUsage()
    @State private var confirmClearOriginals = false
    @State private var confirmClearPreviews = false

    private var totalBytes: Int64 {
        originals.bytes + previews.bytes + uploads.pendingBytes
    }

    private var totalCount: Int {
        originals.count + previews.count + uploads.pendingCount
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summary

                usageCard(
                    icon: "photo.on.rectangle.angled",
                    title: "原图 / 原片",
                    usage: originals,
                    detail: "本地导入的原始素材，以及你点过「原图」后留在本机的副本。详情页预览会优先使用它们，不再走网络。",
                    actionTitle: originals.isEmpty ? nil : "清理",
                    destructive: false
                ) {
                    confirmClearOriginals = true
                }

                usageCard(
                    icon: "rectangle.compress.vertical",
                    title: "兼容预览",
                    usage: previews,
                    detail: "相册封面、加载过的照片兼容版（浏览图/缩略图）以及 720p 视频。清理后不影响原图，需要时会按需重新下载。",
                    actionTitle: previews.isEmpty ? nil : "清理",
                    destructive: false
                ) {
                    confirmClearPreviews = true
                }

                pendingCard

                Text("卸载 App 或在系统设置里清除数据会一并删除这些文件；原图清理后，下次进详情会先显示兼容版，需要时再重新加载。")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.ink2.opacity(0.65))
                    .lineSpacing(3)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("本地缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { reload() }
        .onChange(of: uploads.tasks) { _ in reload() }
        .confirmationDialog("清理后，已加载的原图/原片会从本机删除；下次预览需要重新加载。",
                            isPresented: $confirmClearOriginals,
                            titleVisibility: .visible) {
            Button("清理原图", role: .destructive) {
                OriginalStore.clearAll()
                reload()
                app.showToast("已清理原图缓存")
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清理兼容预览不会删除原图，只是下次要多下载一次。",
                            isPresented: $confirmClearPreviews,
                            titleVisibility: .visible) {
            Button("清理兼容预览", role: .destructive) {
                LocalPreview.clearAll()
                ImageCache.shared.removeAll()
                reload()
                app.showToast("已清理兼容预览")
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - 总览

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("本机媒体占用")
                .font(.system(size: 12.5))
                .foregroundColor(Theme.ink2)
            Text(sizeText(totalBytes))
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundColor(Theme.ink)
            Text("共 \(totalCount) 项 · 原图 \(originals.count) · 兼容预览 \(previews.count) · 待上传 \(uploads.pendingCount)")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .fsCard()
    }

    // MARK: - 分类卡片

    private func usageCard(icon: String, title: String, usage: MediaCacheUsage,
                           detail: String, actionTitle: String?,
                           destructive: Bool, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundColor(Theme.primary)
                    .frame(width: 24)

                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(Theme.ink)

                Spacer()

                Text(sizeText(usage.bytes))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.ink)
            }

            if !usage.isEmpty {
                Text(breakdown(usage))
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2)
            }

            Text(detail)
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2.opacity(0.85))
                .lineSpacing(2.5)

            if let actionTitle {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(destructive ? Theme.danger : Theme.primaryDark)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Theme.chipBg)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fsCard()
    }

    private var pendingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: 16))
                    .foregroundColor(Theme.primary)
                    .frame(width: 24)
                Text("待上传原片")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(Theme.ink)
                Spacer()
                Text(sizeText(uploads.pendingBytes))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.ink)
            }

            Text("\(uploads.pendingCount) 项还在同步队列里")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2)

            Text("导入后尚未传完的原始素材。上传成功后会归档到「原图 / 原片」，不会从本机直接丢掉。")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2.opacity(0.85))
                .lineSpacing(2.5)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fsCard()
    }

    // MARK: - 工具

    private func reload() {
        originals = OriginalStore.usage()
        previews = LocalPreview.usage()
    }

    private func breakdown(_ u: MediaCacheUsage) -> String {
        var parts: [String] = []
        if u.photos > 0 { parts.append("\(u.photos) 张照片") }
        if u.videos > 0 { parts.append("\(u.videos) 个视频") }
        parts.append("共 \(u.count) 项")
        return parts.joined(separator: " · ")
    }

    private func sizeText(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        guard bytes >= 1024 else { return "\(bytes) B" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = bytes >= 1024 * 1024 ? [.useMB, .useGB] : [.useKB, .useMB]
        return f.string(fromByteCount: bytes)
    }
}
