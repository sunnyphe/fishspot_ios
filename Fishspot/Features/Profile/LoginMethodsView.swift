import SwiftUI

/// 「我的 → 登录方式」：按设备型号只提供对应的生物识别开关
/// （实体 Home 键机型为指纹登录，面容机型为面容登录）
struct LoginMethodsView: View {
    @EnvironmentObject var app: AppState

    @State private var busy = false
    @State private var error = ""

    private var methodName: String { BiometricAuth.loginMethodName }
    private var icon: String { BiometricAuth.loginMethodIcon }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: icon)
                        .font(.system(size: 17))
                        .foregroundColor(Theme.primary)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(methodName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Theme.ink)
                        Text("开启后，下次可使用\(BiometricAuth.biometryName)快速登录当前账号")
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
                app.showToast("已开启\(methodName)")
            } catch let e as BiometricError {
                if case .cancelled = e {
                    error = "已取消\(BiometricAuth.biometryName)验证，未开启"
                } else {
                    error = e.localizedDescription
                }
            } catch {
                self.error = error.localizedDescription
            }
        } else {
            app.disableFaceID()
            app.showToast("已关闭\(methodName)")
        }
    }
}
