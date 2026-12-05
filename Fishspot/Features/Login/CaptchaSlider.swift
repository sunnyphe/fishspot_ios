import SwiftUI

/// 滑块人机验证：服务端只下发缺口图与容差，坐标不下发，
/// 判定通过后返回一次性凭证 captchaPass —— 与网页版 /api/auth/challenge 一致。
///
/// 轨道高度、图片铺满方式都按网页的 `.cap-track`（46px、background-size:100% 100%）对齐：
/// 图片必须是「拉伸铺满」而不是「等比填充裁剪」，否则缺口在屏幕上的位置
/// 与判定用的百分比不是同一个基准，拖到眼看对上了也会判错。
struct CaptchaSlider: View {
    @Binding var passed: Bool
    @Binding var pass: String?

    private enum Phase: Equatable { case loading, ready, failed }

    @State private var phase: Phase = .loading
    @State private var challenge: CaptchaChallenge?
    @State private var image: UIImage?
    @State private var offset: CGFloat = 0
    @State private var dragStart: CGFloat = 0
    @State private var dragging = false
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

                    if phase == .ready {
                        knobView.offset(x: offset + shake)
                    }
                }
                .frame(width: geo.size.width, height: trackH)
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
        // 登录失败时 LoginView 会把 passed 置回 false：这时服务端的一次性票据已经作废，
        // 滑块必须回到起点并换一张图，否则界面停在右侧看图是「已通过」。
        .onChange(of: passed) { nowPassed in
            if !nowPassed && phase == .ready && offset > 0 {
                offset = 0
                dragStart = 0
                tip = "按住滑块，拖到缺口处"
                Task { await load(force: true) }
            }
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
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard phase == .ready, !passed, !checking else { return }
                        if !dragging {
                            dragging = true
                            dragStart = offset
                        }
                        let maxX = max(0, width - knob)
                        let raw = dragStart + value.translation.width
                        offset = min(max(0, raw), maxX)
                    }
                    .onEnded { _ in
                        dragging = false
                        guard phase == .ready, !passed, !checking else { return }
                        if offset <= 0.5 {
                            offset = 0
                            return
                        }
                        Task { await submit() }
                    }
            )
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
        dragStart = 0
        passed = false
        pass = nil
        tip = "正在加载验证…"
        defer { loading = false }

        var lastError = "网络异常"
        // 发送层对 GET 已重试 3 次；这里再兜 2 轮，覆盖「请求通了但图片解不出来」这类情况。
        for attempt in 0..<2 {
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
                tip = "验证通过"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else {
                pass = nil
                passed = false
                tip = (r.expired == true) ? "验证已过期，正在换一张…" : "没对上，再试一次"
                offset = 0
                dragStart = 0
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
            dragStart = 0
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
