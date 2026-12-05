import SwiftUI

struct LoginView: View {
    @EnvironmentObject var app: AppState

    @State private var phone = ""
    @State private var password = ""
    @State private var captchaOK = false
    @State private var captchaPass: String?
    @State private var busy = false
    @State private var error = ""
    @State private var legalDoc: LegalDoc?

    private let lead = "上传照片、视频，小包钓点将自动读取照片或视频定位信息，形成你的专属钓点集。一个相册即是一个钓点。"

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                BrandLogo(width: 208)
                    .padding(.top, 54)

                Text(lead)
                    .font(.system(size: 13.5))
                    .foregroundColor(Theme.ink2)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .padding(.top, 20)
                    .padding(.horizontal, 4)

                VStack(spacing: 12) {
                    TextField("手机号", text: $phone)
                        .keyboardType(.numberPad)
                        .textContentType(.username)
                        .fsField()

                    SecureField("密码", text: $password)
                        .textContentType(.password)
                        .fsField()

                    CaptchaSlider(passed: $captchaOK, pass: $captchaPass)

                    if !error.isEmpty {
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundColor(Theme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 6) {
                            if busy { ProgressView().tint(.white).scaleEffect(0.8) }
                            Text(busy ? "登录中…" : "进入小包钓点")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(canSubmit ? Theme.primary : Theme.primary.opacity(0.55))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .disabled(!canSubmit || busy)
                }
                .padding(.top, 26)

                HStack(spacing: 6) {
                    Text("登录即表示同意")
                    Button("《用户协议》") { legalDoc = LegalDoc.load(.terms) }
                    Text("与")
                    Button("《隐私政策》") { legalDoc = LegalDoc.load(.privacy) }
                }
                .font(.system(size: 11.5))
                .foregroundColor(Theme.ink2)
                .padding(.top, 20)
                .padding(.bottom, 30)
            }
            .padding(.horizontal, 24)
        }
        .background(Theme.bg.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .sheet(item: $legalDoc) { doc in
            LegalView(doc: doc)
        }
    }

    private var canSubmit: Bool {
        phone.count == 11 && password.count >= 1 && captchaOK && !busy
    }

    private func submit() async {
        guard canSubmit else { return }
        error = ""
        busy = true
        defer { busy = false }
        do {
            try await app.login(phone: phone, password: password, captchaPass: captchaPass)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            self.error = error.localizedDescription
            captchaOK = false
            captchaPass = nil
        }
    }
}
