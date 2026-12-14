import SwiftUI

/// 设计 token 与手机版网页保持一一对应（webapp/static/style.css 的 :root）
enum Theme {
    static let primary = Color(hex: 0xE8792B)      // --primary
    static let primaryDark = Color(hex: 0xB85413)  // --primary-dark
    static let accent = Color(hex: 0xF0A45C)       // --accent
    static let bg = Color(hex: 0xFDF6EE)           // --bg
    static let card = Color.white
    static let ink = Color(hex: 0x3D2412)          // --ink
    static let ink2 = Color(hex: 0x7D6755)         // --ink-2
    static let line = Color(hex: 0xF1E0CE)         // --line
    static let danger = Color(hex: 0xD9534F)
    static let ok = Color(hex: 0x2E9E6B)
    static let radius: CGFloat = 16
    static let chipBg = Color(hex: 0xFDECDB)
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

extension View {
    /// 白卡片 + 16 圆角 + 暖黑阴影，对应 CSS 的 .card
    func fsCard() -> some View {
        self
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .shadow(color: Theme.ink.opacity(0.10), radius: 12, x: 0, y: 6)
    }

    func fsField() -> some View {
        self
            .padding(.horizontal, 13)
            .frame(height: 46)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Theme.line, lineWidth: 1)
            )
    }
}

struct BrandLogo: View {
    var width: CGFloat = 170

    /// 品牌横图原始比例 1200×333；登录后左上角用的是 height 30 + 圆角 8，
    /// 这里按实际绘制高度等比换算，保持同一套圆角观感（旧版按宽度算 0.22 倍，
    /// 在横图上会变成巨大的胶囊圆角）。
    private var height: CGFloat { width * 333 / 1200 }
    private var cornerRadius: CGFloat { height * 8 / 30 }

    var body: some View {
        Image("BrandLogo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: width)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 顶部提示条，等价网页的 toast
struct ToastView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundColor(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Theme.ink.opacity(0.94))
            .clipShape(Capsule())
            .padding(.bottom, 40)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}
