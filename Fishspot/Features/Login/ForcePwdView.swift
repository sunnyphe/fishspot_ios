import SwiftUI

/// 管理员重置过密码的账号，首次登录必须先改密。
/// 服务端此时只放行 /api/me 与 /api/me/password，所以这一步不能跳过。
struct ForcePwdView: View {
    @EnvironmentObject var app: AppState

    @State private var oldPwd = ""
    @State private var newPwd = ""
    @State private var newPwd2 = ""
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                BrandLogo(width: 168)
                    .padding(.top, 36)

                VStack(spacing: 6) {
                    Text("请先修改密码")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(Theme.ink)
                    Text("该账号的密码已被管理员重置，设置自己的密码后即可进入")
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.ink2)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                }
                .padding(.top, 20)
                .padding(.horizontal, 6)

                VStack(spacing: 12) {
                    field("当前密码") {
                        SecureField("请输入当前密码", text: $oldPwd)
                            .textContentType(.password)
                            .fsField()
                    }
                    field("新密码") {
                        SecureField("至少 8 位，含字母与数字", text: $newPwd)
                            .textContentType(.newPassword)
                            .fsField()
                    }
                    field("确认新密码") {
                        SecureField("请再次输入新密码", text: $newPwd2)
                            .textContentType(.newPassword)
                            .fsField()
                    }

                    if !error.isEmpty {
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundColor(Theme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        Task { await save() }
                    } label: {
                        HStack(spacing: 6) {
                            if busy { ProgressView().tint(.white).scaleEffect(0.8) }
                            Text(busy ? "保存中…" : "保存并进入")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Theme.primary)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
                .padding(.top, 22)

                Button("退出登录") { app.logout() }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(Theme.ink2)
                    .buttonStyle(.plain)
                    .padding(.top, 22)
                    .padding(.bottom, 34)
            }
            .padding(.horizontal, 24)
        }
        .background(Theme.bg.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private func field<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(Theme.ink2)
            content()
        }
    }

    private func save() async {
        error = ""
        guard !oldPwd.isEmpty else {
            error = "请输入当前密码"
            return
        }
        if newPwd.count < 8 {
            error = "密码至少 8 位"
            return
        }
        if newPwd.range(of: "[A-Za-z]", options: .regularExpression) == nil
            || newPwd.range(of: "\\d", options: .regularExpression) == nil {
            error = "密码需同时包含字母与数字"
            return
        }
        if newPwd != newPwd2 {
            error = "两次输入的密码不一致"
            return
        }

        busy = true
        defer { busy = false }
        do {
            try await app.changePassword(old: oldPwd, new: newPwd)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
