import SwiftUI

/// 「我的 → 关于小包钓点」：简单的产品介绍、网址、备案号，最下方提供意见反馈入口。
struct AboutView: View {
    @EnvironmentObject var app: AppState
    @State private var showFeedback = false

    private let siteURL = URL(string: "https://xiaobaodiaodian.xiaobaodiaoyu.cn")!

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(LinearGradient(colors: [Theme.primary, Theme.primaryDark],
                                                 startPoint: .topLeading,
                                                 endPoint: .bottomTrailing))
                        Image(systemName: "fish.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .frame(width: 74, height: 74)

                    Text("小包钓点")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(Theme.ink)
                    Text("一个相册即是一个钓点")
                        .font(.system(size: 12.5))
                        .foregroundColor(Theme.ink2)
                    Text(app.versionText)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.ink2.opacity(0.75))
                }
                .padding(.top, 12)

                VStack(spacing: 0) {
                    aboutRow(title: "官方网站") {
                        Link(destination: siteURL) {
                            Text("xiaobaodiaodian.xiaobaodiaoyu.cn")
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.primaryDark)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    divider
                    aboutRow(title: "备案号") {
                        Text("浙ICP备2026072012号-4A")
                            .font(.system(size: 12.5))
                            .foregroundColor(Theme.ink2)
                    }
                }
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)

                Button {
                    showFeedback = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("意见反馈")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Theme.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("关于小包钓点")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showFeedback) {
            FeedbackView()
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Theme.line)
            .frame(height: 1)
            .padding(.leading, 14)
    }

    private func aboutRow<Content: View>(title: String,
                                         @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13.5))
                .foregroundColor(Theme.ink)
            Spacer(minLength: 12)
            content()
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
    }
}
