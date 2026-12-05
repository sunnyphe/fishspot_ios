import SwiftUI

/// 账号页里的「修改密码」：与网页 `mypwd` 弹窗一致，必须验旧密码。
/// 改完服务端会换发新 token，AppState.applyAuth 会一并更新，不会被踢下线。
struct ChangePwdView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var oldPwd = ""
    @State private var newPwd = ""
    @State private var newPwd2 = ""
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("修改后当前设备会自动换用新登录凭证，其他设备需重新登录。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.ink2)
                        .lineSpacing(3)

                    SecureField("当前密码", text: $oldPwd)
                        .textContentType(.password)
                        .fsField()
                    SecureField("新密码（至少 8 位，含字母与数字）", text: $newPwd)
                        .textContentType(.newPassword)
                        .fsField()
                    SecureField("确认新密码", text: $newPwd2)
                        .textContentType(.newPassword)
                        .fsField()

                    if !error.isEmpty {
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundColor(Theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        Task { await save() }
                    } label: {
                        HStack(spacing: 6) {
                            if busy { ProgressView().tint(.white).scaleEffect(0.8) }
                            Text(busy ? "保存中…" : "保存新密码")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Theme.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)

                    Spacer()
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("修改密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.ink2)
                }
            }
        }
    }

    private func save() async {
        error = ""
        guard !oldPwd.isEmpty else { error = "请输入当前密码"; return }
        guard newPwd.count >= 8 else { error = "新密码至少 8 位"; return }
        guard newPwd.rangeOfCharacter(from: .letters) != nil,
              newPwd.rangeOfCharacter(from: .decimalDigits) != nil else {
            error = "新密码需同时包含字母与数字"
            return
        }
        guard newPwd == newPwd2 else { error = "两次输入的新密码不一致"; return }
        guard newPwd != oldPwd else { error = "新密码不能与当前密码相同"; return }

        busy = true
        defer { busy = false }
        do {
            try await app.changePassword(old: oldPwd, new: newPwd)
            app.showToast("密码已更新")
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
