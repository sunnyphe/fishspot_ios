import SwiftUI

/// 「我的 → 本地缓存」：把 App 沙盒里的媒体分三类摊开——
/// 原图 / 原片档案、兼容预览（列表小图 + 720p 视频）、还没传完的队列原片。
///
/// 这里只做「看 + 清」：清理不会影响服务器上的素材，之后预览需要时会重新下载。
@MainActor
struct LocalCacheView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var uploads = UploadManager.shared
    @ObservedObject private var membership = MembershipStore.shared

    @State private var breakdown = AccountCacheBreakdown.empty
    @State private var confirmClearOriginals = false
    @State private var confirmClearPreviews = false
    @State private var confirmClearOther = false

    private var originals: MediaCacheUsage { breakdown.originals }
    private var previews: MediaCacheUsage { breakdown.previews }
    private var otherUsage: MediaCacheUsage { breakdown.other }

    private var totalBytes: Int64 {
        originals.bytes + previews.bytes + uploads.pendingBytes + otherUsage.bytes
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                summary

                usageCard(
                    icon: "photo.on.rectangle.angled",
                    title: "原图 / 原片",
                    usage: originals,
                    actionTitle: originals.isEmpty ? nil : "清理",
                    destructive: false
                ) {
                    confirmClearOriginals = true
                }

                usageCard(
                    icon: "rectangle.compress.vertical",
                    title: "兼容预览",
                    usage: previews,
                    actionTitle: previews.isEmpty ? nil : "清理",
                    destructive: false
                ) {
                    confirmClearPreviews = true
                }

                if uploads.pendingCount > 0 || membership.isMember {
                    pendingCard
                }

                if breakdown.otherAccountCount > 0 && !otherUsage.isEmpty {
                    usageCard(
                        icon: "person.2.circle",
                        title: "其他账号媒体占用",
                        usage: otherUsage,
                        actionTitle: "清理",
                        destructive: true
                    ) {
                        confirmClearOther = true
                    }
                }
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
        .onChange(of: app.account?.id) { _ in reload() }
        .confirmationDialog("清理后，已加载的云端原图/原片会从本机删除；下次预览需要重新加载。本机本地素材会保留。",
                            isPresented: $confirmClearOriginals,
                            titleVisibility: .visible) {
            Button("清理原图", role: .destructive) {
                OriginalStore.clearAll(preserving: SyncService.shared.localMediaUuids
                                       .union(breakdown.otherOriginalStems))
                reload()
                app.showToast(!SyncService.shared.canBackupToCloud
                              ? "已清理缓存，本机本地素材已保留"
                              : "已清理原图缓存")
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清理兼容预览不会删除原图，也不会删除本机本地素材，只是下次要多下载一次。",
                            isPresented: $confirmClearPreviews,
                            titleVisibility: .visible) {
            Button("清理兼容预览", role: .destructive) {
                LocalPreview.clearAll(preserving: SyncService.shared.localMediaUuids,
                                      preservingStems: breakdown.otherPreviewStems)
                ImageCache.shared.removeAll()
                reload()
                app.showToast(!SyncService.shared.canBackupToCloud
                              ? "已清理缓存，本机本地素材已保留"
                              : "已清理兼容预览")
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清理后，其他账号保存在本机的原图/原片、兼容预览和待上传原片会被删除。切回该账号时云端素材需要重新加载，本机本地素材将无法恢复。",
                            isPresented: $confirmClearOther,
                            titleVisibility: .visible) {
            Button("清理其他账号媒体", role: .destructive) {
                AccountMediaCache.clearOtherAccounts(currentAccountId: app.account?.id)
                ImageCache.shared.removeAll()
                reload()
                app.showToast("已清理其他账号媒体")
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .fsCard()
    }

    // MARK: - 分类卡片

    private func usageCard(icon: String, title: String, usage: MediaCacheUsage,
                           actionTitle: String?,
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
                Text(title == "其他账号媒体占用"
                     ? "\(breakdown.otherAccountCount) 个账号 · \(usageBreakdown(usage))"
                     : usageBreakdown(usage))
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2)
            }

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
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fsCard()
    }

    // MARK: - 工具

    private func reload() {
        breakdown = AccountMediaCache.breakdown(currentAccountId: app.account?.id)
    }

    private func usageBreakdown(_ u: MediaCacheUsage) -> String {
        var parts: [String] = []
        if u.photos > 0 { parts.append("\(u.photos) 张照片") }
        if u.videos > 0 { parts.append("\(u.videos) 个视频") }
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
