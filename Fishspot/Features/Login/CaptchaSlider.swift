import SwiftUI

/// 滑块人机验证：服务端只下发缺口图与本地的容差，坐标不下发，
/// 判定通过后返回一次性凭证 captchaPass —— 与网页版 /api/auth/challenge 完全一致。
struct CaptchaSlider: View {
    @Binding var passed: Bool
    @Binding var pass: String?

    @State private var challenge: CaptchaChallenge?
    @State private var image: UIImage?
    @State private var offset: CGFloat = 0
    @State private var startOffset: CGFloat = 0
    @State private var width: CGFloat = 1
    @State private var tip: String = "正在加载验证…"
    @State private var checking = false
    @State private var shake: CGFloat = 0

    private let knob: CGFloat = 44

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Color(hex: 0xF6E7D6)

                    if let image = image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }

                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(passed ? Theme.ok.opacity(0.92) : Color.white)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(passed ? Theme.ok : Theme.primary.opacity(0.5), lineWidth: 1)
                        )
                        .overlay(
                            Group {
                                if passed {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 17, weight: .bold))
                                        .foregroundColor(.white)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(Theme.primary)
                                }
                            }
                        )
                        .frame(width: knob, height: knob)
                        .offset(x: offset + shake, y: 0)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    guard !passed, !checking else { return }
                                    let maxX = max(0, width - knob)
                                    let raw = startOffset + value.translation.width
                                    offset = min(max(0, raw), maxX)
                                }
                                .onEnded { _ in
                                    guard !passed, !checking else { return }
                                    startOffset = offset
                                    Task { await submit() }
                                }
                        )
                }
                .onAppear { width = max(1, geo.size.width) }
                .onChange(of: geo.size.width) { newValue in width = max(1, newValue) }
            }
            .frame(height: 108)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.line, lineWidth: 1)
            )

            Text(tip)
                .font(.system(size: 12))
                .foregroundColor(passed ? Theme.ok : Theme.ink2)
        }
        .task { await loadChallenge() }
    }

    private func loadChallenge() async {
        do {
            let c: CaptchaChallenge = try await APIClient.shared.get("/api/auth/challenge")
            challenge = c
            image = Self.decode(c.img)
            passed = false
            pass = nil
            offset = 0
            startOffset = 0
            tip = "按住滑块，拖到缺口处"
        } catch {
            tip = "验证加载失败，点此重试"
        }
    }

    private func submit() async {
        guard let c = challenge else { return }
        checking = true
        defer { checking = false }
        let x = Double((offset + knob / 2) / width * 1000)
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
                tip = "没对上，重新试一次"
                offset = 0
                startOffset = 0
                withAnimation(.default) { shake = 6 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withAnimation(.default) { shake = 0 }
                }
                await loadChallenge()
            }
        } catch {
            tip = "校验失败：\(error.localizedDescription)"
            offset = 0
            startOffset = 0
        }
    }

    static func decode(_ raw: String) -> UIImage? {
        var s = raw
        if let r = raw.range(of: "base64,") { s = String(raw[r.upperBound...]) }
        guard let data = Data(base64Encoded: s) else { return nil }
        return UIImage(data: data)
    }
}
