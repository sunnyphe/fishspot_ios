import SwiftUI

struct ProfileSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var legalDoc: LegalDoc?
    @State private var confirmLogout = false
    @State private var showPwd = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    profileHead
                    menu
                    footer
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                        .foregroundColor(Theme.primary)
                }
            }
        }
        .sheet(item: $legalDoc) { doc in
            LegalView(doc: doc)
        }
        .sheet(isPresented: $showPwd) {
            ChangePwdView()
        }
        .confirmationDialog("确定退出登录？", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                dismiss()
                app.logout()
            }
            Button("取消", role: .cancel) {}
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
            row(icon: "lock.rotation", title: "修改密码") {
                showPwd = true
            }
            divider
            row(icon: "doc.text", title: "用户协议") {
                legalDoc = LegalDoc.load(.terms)
            }
            divider
            row(icon: "hand.raised", title: "隐私政策") {
                legalDoc = LegalDoc.load(.privacy)
            }
            divider
            row(icon: "rectangle.portrait.and.arrow.right", title: "退出登录", danger: true) {
                confirmLogout = true
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)
    }

    private var divider: some View {
        Rectangle()
            .fill(Theme.line)
            .frame(height: 1)
            .padding(.leading, 46)
    }

    private func row(icon: String, title: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundColor(danger ? Theme.danger : Theme.primary)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 14.5))
                    .foregroundColor(danger ? Theme.danger : Theme.ink)
                Spacer()
                if !danger {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.ink2.opacity(0.35))
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        VStack(spacing: 4) {
            Text("小包钓点 \(app.versionText)")
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2.opacity(0.7))
            Text("一个相册即是一个钓点")
                .font(.system(size: 11))
                .foregroundColor(Theme.ink2.opacity(0.5))
        }
        .padding(.top, 4)
    }
}
