import SwiftUI

/// 滑块人机验证：服务端只下发缺口图与容差，坐标不下发，
/// 判定通过后返回一次性凭证 captchaPass —— 与网页版 /api/auth/challenge 一致。
///
/// 两个关键实现约束（都是踩过的坑）：
/// 1. 手势必须挂在一块**固定不动**的透明层上，位置用命名坐标空间里的绝对坐标算。
///    早先把 DragGesture 挂在下层那个会跟着 offset 移动的滑块上，拖动时视图边动、
///    手势边重启，translation 反复归零，表现就是「抖动 + 滞后于手指」。
/// 2. 图片是「拉伸铺满」而不是「等比裁剪」：网页用的 background-size:100% 100%，
///    判定也按百分比；等比裁剪会裁掉左右，眼看的缺口位置与判定基准不一致。
struct CaptchaSlider: View {
    @Binding var passed: Bool
    @Binding var pass: String?

    /// 父级换一张（例如验证码发出后票据作废、登录失败）时把它 +1
    var reloadToken: Int = 0
    /// 验证通过后通知父页面（用于刷新本机是否已受信任）
    var onPass: (() -> Void)? = nil

    private enum Phase: Equatable { case loading, ready, failed }

    private let space = "captchaTrack"

    @State private var phase: Phase = .loading
    @State private var challenge: CaptchaChallenge?
    @State private var image: UIImage?
    @State private var offset: CGFloat = 0
    @State private var width: CGFloat = 1
    @State private var checking = false
    @State private var loading = false
    @State private var tip = "正在加载验证…"
    @State private var shake: CGFloat = 0

    private let knob: CGFloat = 44
    private let trackH: CGFloat = 46

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Color(hex: 0xF7EFE6)

                    if let image = image {
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: geo.size.width, height: trackH)
                    }

                    if passed {
                        Color(hex: 0xFBD6B4).opacity(0.5)
                    } else if offset > 0 {
                        Rectangle()
                            .fill(Color(hex: 0xFBE4CD))
                            .frame(width: min(geo.size.width, offset + knob / 2))
                    }

                    if phase == .ready {
                        knobView.offset(x: offset + shake)
                    }

                    // 手势层：铺满整条轨道且永不移动，因此拖动过程中不会被打断
                    if phase == .ready && !passed {
                        Color.clear
                            .contentShape(Rectangle())
                            .highPriorityGesture(drag)
                    }

                    if phase == .failed {
                        Button {
                            Task { await load(force: true) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("点此重新加载验证")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .foregroundColor(Theme.primaryDark)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if phase == .loading {
                        HStack(spacing: 7) {
                            ProgressView().scaleEffect(0.7)
                            Text("正在加载验证…")
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.ink2)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: geo.size.width, height: trackH)
                .coordinateSpace(name: space)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(passed ? Theme.ok.opacity(0.5) : Theme.line, lineWidth: 1)
                )
                .onAppear { width = max(1, geo.size.width) }
                .onChange(of: geo.size.width) { w in width = max(1, w) }
            }
            .frame(height: trackH)

            HStack(spacing: 8) {
                Text(tip)
                    .font(.system(size: 12))
                    .foregroundColor(passed ? Theme.ok : (phase == .failed ? Theme.danger : Theme.ink2))
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                if phase == .ready && !passed {
                    Button("换一张") { Task { await load(force: true) } }
                        .font(.system(size: 12))
                        .foregroundColor(Theme.primaryDark)
                }
            }
        }
        .task { await load() }
        .onChange(of: reloadToken) { _ in
            offset = 0
            Task { await load(force: true) }
        }
    }

    private var knobView: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(passed ? Theme.primary : Color.white)
            .frame(width: knob, height: knob)
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(passed ? Theme.primary : Color(hex: 0xE2CDB6), lineWidth: 1)
            )
            .overlay(
                Image(systemName: passed ? "checkmark" : "chevron.right")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(passed ? .white : Theme.primaryDark)
            )
            .shadow(color: Theme.ink.opacity(0.12), radius: 4, x: 0, y: 2)
            .allowsHitTesting(false)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
            .onChanged { v in
                guard phase == .ready, !passed, !checking else { return }
                let maxX = max(0, width - knob)
                let next = min(max(0, v.location.x - knob / 2), maxX)
                if abs(next - offset) > 0.01 { offset = next }
            }
            .onEnded { _ in
                guard phase == .ready, !passed, !checking else { return }
                if offset <= 0.5 {
                    offset = 0
                    return
                }
                Task { await submit() }
            }
    }

    // MARK: - 加载

    private func load(force: Bool = false) async {
        if loading { return }
        if !force, phase == .ready { return }
        loading = true
        phase = .loading
        challenge = nil
        image = nil
        offset = 0
        passed = false
        pass = nil
        tip = "正在加载验证…"
        defer { loading = false }

        var lastError = "网络异常"
        // 挑战接口失败时快速进入可点击重试状态，不要多轮 timeout 叠在一起拖慢登录页
        for attempt in 0..<1 {
            do {
                let c = try await APIClient.shared.captchaChallenge()
                guard let img = Self.decode(c.img) else {
                    throw APIError.decoding("验证图片解码失败")
                }
                challenge = c
                image = img
                phase = .ready
                tip = "按住滑块，拖到缺口处"
                return
            } catch is CancellationError {
                if attempt == 0 { continue }
                lastError = "请求被中断"
            } catch {
                lastError = error.localizedDescription
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        phase = .failed
        tip = "验证加载失败：\(lastError)"
    }

    private func submit() async {
        guard let c = challenge, width > 1 else { return }
        checking = true
        tip = "正在校验…"
        defer { checking = false }

        let x = Double(min(max((offset + knob / 2) / width * 1000, 0), 1000))
        do {
            let r: CaptchaResult = try await APIClient.shared.post(
                "/api/auth/captcha/check",
                json: ["id": c.id, "x": x]
            )
            if r.ok, let p = r.pass {
                passed = true
                pass = p
                if let dt = r.deviceToken, !dt.isEmpty { DeviceTrust.save(dt) }
                onPass?()
                tip = "验证通过"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else {
                pass = nil
                passed = false
                tip = (r.expired == true) ? "验证已过期，正在换一张…" : "没对上，再试一次"
                offset = 0
                withAnimation(.default) { shake = 6 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withAnimation(.default) { shake = 0 }
                }
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                await load(force: true)
            }
        } catch {
            tip = "校验失败：\(error.localizedDescription)"
            offset = 0
        }
    }

    static func decode(_ raw: String) -> UIImage? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: "base64,") { s = String(s[r.upperBound...]) }
        s = s.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        guard !s.isEmpty,
              let data = Data(base64Encoded: s, options: [.ignoreUnknownCharacters]) else { return nil }
        return UIImage(data: data)
    }
}
