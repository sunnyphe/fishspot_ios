import SwiftUI

@MainActor
struct ProfileTabView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var mgr = UploadManager.shared
    @ObservedObject private var membership = MembershipStore.shared

    @State private var legalDoc: LegalDoc?
    @State private var confirmLogout = false
    @State private var showPwd = false
    // 开发阶段临时功能：正式版移除（连同 DebugLog.swift 与菜单里的开关）
    @AppStorage(DebugLog.enabledKey) private var debugLogUpload = true

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 18) {
                    profileHead
                    menu
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            // 版本/协议/标语固定在页面底部（标签栏上方）
            footer
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 55)
        }
        .background(Theme.bg.ignoresSafeArea())
        .sheet(item: $legalDoc) { doc in
            LegalView(doc: doc)
        }
        .sheet(isPresented: $showPwd) {
            ChangePwdView()
        }
    }

    private var profileHead: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Theme.accent)
                Text(String((app.account?.name ?? "钓").prefix(1)))
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(Theme.ink)
            }
            .frame(width: 58, height: 58)

            VStack(alignment: .leading, spacing: 3) {
                Text(app.account?.name ?? "未登录")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Theme.ink)
                Text(app.account?.phone ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(Theme.ink2)
                Text(app.account?.role ?? "")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.primaryDark)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Theme.chipBg)
                    .clipShape(Capsule())
            }

            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)
    }

    private var menu: some View {
        VStack(spacing: 0) {
            NavigationLink {
                MembershipView()
            } label: {
                rowContent(icon: "crown.fill",
                           title: membership.isMember ? "会员中心" : "成为会员")
            }
            .buttonStyle(.plain)
            divider
            // 非会员为纯本地模式，不存在同步队列；会员才显示上传/下载任务
            if membership.isMember {
                NavigationLink {
                    ImportQueueView()
                } label: {
                    rowContent(icon: "arrow.up.arrow.down.circle", title: "同步队列",
                               badgeDot: mgr.hasActiveTasks)
                }
                .buttonStyle(.plain)
                divider
            }
            NavigationLink {
                LocalCacheView()
            } label: {
                rowContent(icon: "internaldrive", title: "本地缓存")
            }
            .buttonStyle(.plain)
            divider
            NavigationLink {
                LoginMethodsView()
            } label: {
                rowContent(icon: BiometricAuth.loginMethodIcon, title: "登录方式")
            }
            .buttonStyle(.plain)
            divider
            NavigationLink {
                AboutView()
            } label: {
                rowContent(icon: "info.circle", title: "关于小包钓点")
            }
            .buttonStyle(.plain)
            divider
            row(icon: "lock.rotation", title: "修改密码") {
                showPwd = true
            }
            divider
            debugLogRow
            divider
            logoutRow
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)
    }

    /// 退出登录这一行。确认框必须挂在这个按钮本身上：挂在页面根视图时，
    /// 弹出层会以整页中心为锚点跑到屏幕中间，而不是按钮旁边。
    private var logoutRow: some View {
        Button {
            confirmLogout = true
        } label: {
            rowContent(icon: "rectangle.portrait.and.arrow.right", title: "退出登录", danger: true)
        }
        .buttonStyle(.plain)
        .confirmationDialog("确定退出登录？", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                app.logout()
            }
            Button("取消", role: .cancel) {}
        }
    }

    // 开发阶段临时功能：正式版本需要整体移除
    private var debugLogRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 15))
                .foregroundColor(Theme.primary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text("调试日志上传")
                    .font(.system(size: 14.5))
                    .foregroundColor(Theme.ink)
                Text("开发调试用，正式版移除")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.ink2.opacity(0.7))
            }
            Spacer()
            Toggle("", isOn: $debugLogUpload)
                .labelsHidden()
                .tint(Theme.primary)
                .onChange(of: debugLogUpload) { on in
                    DebugLog.shared.setEnabled(on)
                }
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
    }

    private var divider: some View {
        Rectangle()
            .fill(Theme.line)
            .frame(height: 1)
            .padding(.leading, 46)
    }

    private func row(icon: String, title: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            rowContent(icon: icon, title: title, danger: danger, chevron: !danger)
        }
        .buttonStyle(.plain)
    }

    /// 菜单行的外观。抽出来是为了让 NavigationLink 与 Button 共用同一套排版，
    /// 不然「同步队列」一行会比上下邻居高几像素。
    private func rowContent(icon: String, title: String, danger: Bool = false,
                            badge: String? = nil, badgeDot: Bool = false,
                            chevron: Bool = true) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundColor(danger ? Theme.danger : Theme.primary)
                .frame(width: 22)
            Text(title)
                .font(.system(size: 14.5))
                .foregroundColor(danger ? Theme.danger : Theme.ink)
            Spacer()
            if badgeDot {
                Circle()
                    .fill(Theme.primary)
                    .frame(width: 8, height: 8)
            }
            if let badge {
                Text(badge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(Theme.primary)
                    .clipShape(Capsule())
            }
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.ink2.opacity(0.35))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .contentShape(Rectangle())
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Text("小包钓点 \(app.versionText)")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2.opacity(0.7))

            // 协议不再占一级菜单，收在版本号下面，保持「关于」区域的常规排法
            HStack(spacing: 6) {
                Button("用户协议") { legalDoc = LegalDoc.load(.terms) }
                Text("·").foregroundColor(Theme.ink2.opacity(0.35))
                Button("隐私政策") { legalDoc = LegalDoc.load(.privacy) }
            }
            .font(.system(size: 11.5))
            .foregroundColor(Theme.primaryDark)
            .buttonStyle(.plain)

            Text("一个相册即是一个钓点")
                .font(.system(size: 11))
                .foregroundColor(Theme.ink2.opacity(0.5))
                .padding(.top, 2)
        }
        .padding(.top, 6)
    }
}
