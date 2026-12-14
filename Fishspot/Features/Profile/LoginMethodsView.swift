import SwiftUI

/// 「我的 → 登录方式」：目前提供面容登录开关
struct LoginMethodsView: View {
    @EnvironmentObject var app: AppState

    @State private var busy = false
    @State private var error = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "faceid")
                        .font(.system(size: 17))
                        .foregroundColor(Theme.primary)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("面容登录")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Theme.ink)
                        Text("开启后，下次可使用面容 ID 快速登录当前账号")
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    Toggle("", isOn: Binding(
                        get: { app.faceIDEnabled },
                        set: { next in
                            Task { await toggle(next) }
                        }
                    ))
                    .labelsHidden()
                    .tint(Theme.primary)
                    .disabled(busy)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)

                if !error.isEmpty {
                    Text(error)
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.danger)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("面容信息由系统保管，小包钓点只会得到验证是否通过的结果。关闭开关后，本机保存的面容登录凭证会立即清除。")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2.opacity(0.8))
                    .lineSpacing(3)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("登录方式")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggle(_ on: Bool) async {
        guard !busy else { return }
        error = ""
        if on {
            busy = true
            defer { busy = false }
            do {
                try await app.enableFaceID()
                app.showToast("已开启面容登录")
            } catch let e as BiometricError {
                if case .cancelled = e {
                    error = "已取消面容验证，未开启"
                } else {
                    error = e.localizedDescription
                }
            } catch {
                self.error = error.localizedDescription
            }
        } else {
            app.disableFaceID()
            app.showToast("已关闭面容登录")
        }
    }
}
