import SwiftUI

/// 登录 / 注册 / 找回密码，四套入口共用一张页面（与网页版行为一一对应）：
/// - 密码登录：手机号 + 密码 + 滑块
/// - 验证码登录：手机号 + 滑块 + 短信码
/// - 注册：手机号 + 滑块 + 短信码 + 密码（昵称由后端自动分配）
/// - 找回密码：手机号 + 滑块 + 短信码 + 新密码，成功后直接登录
struct LoginView: View {
    @EnvironmentObject var app: AppState

    private enum Mode { case pwd, sms, register, reset }

    @State private var mode: Mode = .pwd
    @State private var phone = ""
    @State private var password = ""
    @State private var password2 = ""
    @State private var code = ""
    @State private var captchaOK = false
    @State private var captchaPass: String?
    @State private var reloadToken = 0
    @State private var busy = false
    @State private var sending = false
    @State private var error = ""
    @State private var notice = ""
    @State private var cd = 0
    @State private var cdTask: Task<Void, Never>?
    @State private var legalDoc: LegalDoc?
    @State private var bioBusy = false
    @State private var bioAutoDone = false
    /// 本机是否已有服务端签发的免滑块信任凭证
    @State private var hasTrustedDevice = DeviceTrust.hasToken
    /// 当前页面是否展示滑块（信任凭证失效时重新展示）
    @State private var showCaptcha = !DeviceTrust.hasToken

    private let lead = "导入照片、视频，小包钓点将自动读取照片或视频定位信息，形成你的专属钓点集。一个相册即是一个钓点。"

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                BrandLogo(width: isLoginTab ? 200 : 168)
                    .padding(.top, isLoginTab ? 40 : 26)

                if isLoginTab {
                    Text(lead)
                        .font(.system(size: 13.5))
                        .foregroundColor(Theme.ink2)
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                        .padding(.top, 18)
                        .padding(.horizontal, 4)

                    segBar.padding(.top, 18)
                } else {
                    VStack(spacing: 6) {
                        Text(mode == .register ? "注册新账号" : "找回密码")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(Theme.ink)
                        // 注册页只保留标题，不再展示说明文案
                        if mode == .reset {
                            Text("验证手机号后设置新密码，验证码 5 分钟内有效")
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.ink2)
                                .multilineTextAlignment(.center)
                                .lineSpacing(3)
                        }
                    }
                    .padding(.top, 20)
                    .padding(.horizontal, 6)
                }

                VStack(spacing: 12) {
                    field("手机号") {
                        TextField("11 位手机号", text: $phone)
                            .keyboardType(.numberPad)
                            .textContentType(.username)
                            .fsField()
                            .onChange(of: phone) { v in
                                let normalized = normalizePhone(v)
                                if normalized != v { phone = normalized }
                            }
                    }

                    if mode == .pwd {
                        field("密码") {
                            SecureField("请输入密码", text: $password)
                                .textContentType(.password)
                                .fsField()
                        }
                    }

                    if showCaptcha {
                        CaptchaSlider(passed: $captchaOK, pass: $captchaPass,
                                      reloadToken: reloadToken) {
                            hasTrustedDevice = DeviceTrust.hasToken
                        }
                    }

                    if mode != .pwd {
                        field("短信验证码") { codeRow }
                    }

                    if mode == .register || mode == .reset {
                        field(mode == .register ? "密码" : "新密码") {
                            SecureField("至少 8 位，含字母与数字", text: $password)
                                .textContentType(.newPassword)
                                .fsField()
                        }
                        field(mode == .register ? "确认密码" : "确认新密码") {
                            SecureField("请再次输入密码", text: $password2)
                                .textContentType(.newPassword)
                                .fsField()
                        }
                    }

                    if !error.isEmpty {
                        hint(error, color: Theme.danger)
                    } else if !notice.isEmpty {
                        hint(notice, color: Theme.ok)
                    }

                    mainButton

                    if isLoginTab && app.faceIDEnabled && app.canUseFaceIDLogin {
                        faceIDButton
                    }
                }
                .padding(.top, 20)

                footLinks.padding(.top, 18)

                legalLine
                    .padding(.top, 14)
                    .padding(.bottom, 34)
            }
            .padding(.horizontal, 24)
        }
        .background(Theme.bg.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .sheet(item: $legalDoc) { doc in
            LegalView(doc: doc)
        }
        .task {
            // 开启面容登录后，进到登录页自动弹一次系统验证
            guard !bioAutoDone else { return }
            bioAutoDone = true
            if app.faceIDEnabled && app.canUseFaceIDLogin && !app.isBooting {
                await faceIDLogin()
            }
        }
        .onDisappear { cdTask?.cancel() }
    }

    // MARK: - 子视图

    private var isLoginTab: Bool { mode == .pwd || mode == .sms }

    private var segBar: some View {
        HStack(spacing: 0) {
            segBtn("密码登录", .pwd)
            segBtn("验证码登录", .sms)
        }
        .padding(3)
        .background(Theme.chipBg)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func segBtn(_ title: String, _ m: Mode) -> some View {
        Button {
            switchMode(m)
        } label: {
            Text(title)
                .font(.system(size: 13, weight: mode == m ? .semibold : .regular))
                .foregroundColor(mode == m ? Theme.primaryDark : Theme.ink2)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(mode == m ? Color.white : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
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

    private var codeRow: some View {
        HStack(spacing: 8) {
            TextField("6 位数字", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .fsField()
                .onChange(of: code) { v in
                    let digits = String(v.filter { $0.isNumber }.prefix(6))
                    if digits != v { code = digits }
                }

            Button {
                Task { await sendCode() }
            } label: {
                Text(sendTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(canSend ? .white : Theme.ink2)
                    .frame(width: 106)
                    .frame(height: 46)
                    .background(canSend ? Theme.primary : Theme.chipBg)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
        }
    }

    private var mainButton: some View {
        Button {
            Task { await submit() }
        } label: {
            HStack(spacing: 6) {
                if busy { ProgressView().tint(.white).scaleEffect(0.8) }
                Text(busy ? "处理中…" : actionTitle)
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(formFilled ? Theme.primary : Theme.primary.opacity(0.55))
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private var faceIDButton: some View {
        Button {
            Task { await faceIDLogin() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: BiometricAuth.loginMethodIcon)
                    .font(.system(size: 15))
                Text(bioBusy ? "验证中…" : BiometricAuth.loginMethodName)
                    .font(.system(size: 14.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .foregroundColor(Theme.primaryDark)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Theme.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(bioBusy || busy)
    }

    private var footLinks: some View {        HStack(spacing: 10) {
            if isLoginTab {
                link("忘记密码？") { switchMode(.reset) }
                Text("·").foregroundColor(Theme.ink2.opacity(0.5))
                link("注册新账号") { switchMode(.register) }
            } else if mode == .register {
                Text("已有账号？")
                    .foregroundColor(Theme.ink2)
                link("直接登录") { switchMode(.pwd) }
            } else {
                link("← 返回登录") { switchMode(.pwd) }
            }
        }
        .font(.system(size: 12.5))
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .foregroundColor(Theme.primaryDark)
                .font(.system(size: 12.5, weight: .medium))
        }
        .buttonStyle(.plain)
    }

    private var legalLine: some View {
        HStack(spacing: 4) {
            Text("\(isLoginTab ? "登录" : (mode == .register ? "注册" : "重置"))即表示同意")
            Button("《用户协议》") { legalDoc = LegalDoc.load(.terms) }
                .foregroundColor(Theme.primaryDark)
            Text("与")
            Button("《隐私政策》") { legalDoc = LegalDoc.load(.privacy) }
                .foregroundColor(Theme.primaryDark)
        }
        .font(.system(size: 11.5))
        .foregroundColor(Theme.ink2)
        .buttonStyle(.plain)
    }

    private func hint(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 文案与状态

    private var actionTitle: String {
        switch mode {
        case .pwd: return "进入小包钓点"
        case .sms: return "登录"
        case .register: return "注册并进入"
        case .reset: return "重置密码并登录"
        }
    }

    private var scene: String {
        switch mode {
        case .register: return "register"
        case .reset: return "reset"
        default: return "login"
        }
    }

    private var sendTitle: String {
        if sending { return "发送中…" }
        return cd > 0 ? "\(cd)s 后重发" : "获取验证码"
    }

    private var canSend: Bool {
        cd == 0 && !sending && !busy && phone.count == 11
    }

    /// 只用于按钮配色：真正的校验在 submit() 里逐条给出提示，
    /// 这样点一个「看起来不能点」的按钮也会有明确原因，而不是毫无反应。
    private var formFilled: Bool {
        guard phone.count == 11 else { return false }
        switch mode {
        case .pwd:
            return !password.isEmpty && (hasTrustedDevice || captchaOK)
        case .sms:
            return code.count == 6
        case .register, .reset:
            return code.count == 6 && password.count >= 8 && password2.count >= 8
        }
    }

    // MARK: - 交互

    /// 手机号输入归一化：iOS 键盘自动填充会带国际区号（`+86 138…` / `86138…` / `0086…`），
    /// 这里把区号剥掉再截成 11 位纯手机号，避免输入框里出现 `86138…`。
    private func normalizePhone(_ raw: String) -> String {
        var digits = raw.filter { $0.isNumber }
        if digits.hasPrefix("0086"), digits.count > 11 {
            digits.removeFirst(4)
        } else if digits.hasPrefix("86"), digits.count > 11 {
            digits.removeFirst(2)
        }
        return String(digits.prefix(11))
    }

    private func switchMode(_ m: Mode) {
        guard mode != m, !busy else { return }
        mode = m
        error = ""
        notice = ""
        code = ""
        password = ""
        password2 = ""
        cd = 0
        cdTask?.cancel()
        if hasTrustedDevice {
            captchaOK = false
            captchaPass = nil
            showCaptcha = false
        } else {
            showCaptcha = true
            resetCaptcha()
        }
    }

    private func resetCaptcha() {
        captchaOK = false
        captchaPass = nil
        reloadToken += 1
    }

    /// 服务端拒绝本机信任凭证（过期/签名不符）时，退回滑块验证
    private func handleCaptchaRejection(_ error: Error) {
        guard error.localizedDescription.contains("滑块") else { return }
        DeviceTrust.clear()
        hasTrustedDevice = false
        showCaptcha = true
        resetCaptcha()
    }

    private func startCountdown(_ seconds: Int) {
        cdTask?.cancel()
        cd = max(1, seconds)
        cdTask = Task { @MainActor in
            while cd > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                cd -= 1
            }
        }
    }

    private func faceIDLogin() async {
        guard !bioBusy, !busy else { return }
        bioBusy = true
        error = ""
        notice = ""
        defer { bioBusy = false }
        do {
            try await app.loginWithFaceID()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch let e as BiometricError {
            // 用户主动取消不弹红字，避免自动弹起时显得像出错
            if case .cancelled = e { return }
            self.error = e.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func sendCode() async {
        error = ""
        notice = ""
        guard phone.count == 11 else {
            error = "请输入正确的 11 位手机号"
            return
        }
        if !hasTrustedDevice {
            guard captchaOK, captchaPass != nil else {
                error = "请先拖动滑块完成验证"
                return
            }
        }
        guard !sending, cd == 0 else { return }

        sending = true
        defer { sending = false }
        do {
            let r = try await APIClient.shared.sendSMS(
                phone: phone,
                scene: scene,
                captchaPass: hasTrustedDevice ? nil : captchaPass,
                deviceToken: hasTrustedDevice ? DeviceTrust.token : nil
            )
            startCountdown(r.cooldown ?? 60)
            notice = "验证码已发送，5 分钟内有效"
            if let d = r.debugCode, !d.isEmpty { code = d }
        } catch {
            self.error = error.localizedDescription
            handleCaptchaRejection(error)
        }
        // 旧服务端没有设备信任凭证时，滑块凭证一次性的，发一次码就换一张
        if !hasTrustedDevice {
            resetCaptcha()
        } else {
            captchaOK = false
            captchaPass = nil
            showCaptcha = false
        }
    }

    private func passwordProblem() -> String? {
        if password.count < 8 { return "密码至少 8 位" }
        if password.range(of: "[A-Za-z]", options: .regularExpression) == nil
            || password.range(of: "\\d", options: .regularExpression) == nil {
            return "密码需同时包含字母与数字"
        }
        if password != password2 { return "两次输入的密码不一致" }
        return nil
    }

    private func submit() async {
        guard !busy else { return }
        error = ""
        notice = ""

        guard phone.count == 11 else {
            error = "请输入正确的 11 位手机号"
            return
        }

        // 先做本地校验，避免按钮闪一下「处理中」再弹提示
        switch mode {
        case .pwd:
            if password.isEmpty {
                error = "请输入密码"
                return
            }
            if !hasTrustedDevice && (!captchaOK || captchaPass == nil) {
                error = "请先拖动滑块完成验证"
                return
            }
        case .sms:
            if code.count != 6 {
                error = "请输入 6 位短信验证码"
                return
            }
        case .register, .reset:
            if code.count != 6 {
                error = "请先获取并填写短信验证码"
                return
            }
            if let p = passwordProblem() {
                error = p
                return
            }
        }

        busy = true
        defer { busy = false }

        do {
            switch mode {
            case .pwd:
                try await app.login(
                    phone: phone,
                    password: password,
                    captchaPass: hasTrustedDevice ? nil : captchaPass,
                    deviceToken: hasTrustedDevice ? DeviceTrust.token : nil
                )
            case .sms:
                try await app.loginSMS(phone: phone, code: code)
            case .register:
                try await app.register(phone: phone, code: code, password: password)
            case .reset:
                try await app.resetBySMS(phone: phone, code: code, password: password)
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            self.error = error.localizedDescription
            handleCaptchaRejection(error)
            switch mode {
            case .pwd:
                if !hasTrustedDevice { resetCaptcha() }
            case .register, .reset:
                code = ""
                if !hasTrustedDevice { resetCaptcha() }
            case .sms:
                code = ""
            }
        }
    }
}
