import SwiftUI

struct MainView: View {
    @EnvironmentObject var app: AppState
    @Namespace private var ns

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            Group {
                switch app.tab {
                case .album:
                    NavigationStack {
                        AlbumView(namespace: ns)
                            .navPageChrome(title: "小包钓点")
                    }
                case .map:
                    NavigationStack {
                        SpotsMapView(namespace: ns)
                            .navPageChrome(title: "地图")
                    }
                case .mine:
                    NavigationStack {
                        ProfileTabView()
                            .navPageChrome(title: "我的")
                    }
                }
            }
            .zIndex(0)

            if let spot = app.openedSpot {
                SpotDetailView(spot: spot, namespace: ns)
                    .zIndex(20)
                    .transition(.opacity)
            }

            // 方案 3「悬浮胶囊」：底部固定一条悬浮毛玻璃胶囊，选中项整块橙底白字。
            // 放在最上层但低于详情页（zIndex 20），进入详情时隐藏。
            if app.openedSpot == nil {
                VStack {
                    Spacer()
                    FloatingTabBar()
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(25)
                .transition(.opacity)
            }

            if let toast = app.toast {
                VStack {
                    Spacer()
                    ToastView(text: toast)
                        .padding(.bottom, 96)
                }
                .zIndex(40)
                .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $app.showUpload) {
            UploadSheet()
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: app.openedSpot?.id)
        .animation(.easeOut(duration: 0.18), value: app.tab)
    }
}

// MARK: - 顶部标题栏（导航栏）

extension View {
    /// 三个标签页共用的顶部标题栏：标题居中粗体，右侧是圆圈＋导入。
    /// 用系统导航栏承载，滚动时内容会自然地从标题栏下方穿过并被其遮住；
    /// 「我的」里推入二级页时也能保留系统返回按钮。
    func navPageChrome(title: String) -> some View {
        self
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Theme.ink)
                        .kerning(0.3)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    ImportToolbarButton()
                }
            }
    }
}

@MainActor
struct ImportToolbarButton: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var uploads = UploadManager.shared

    var body: some View {
        Button {
            app.showUpload = true
        } label: {
            ZStack {
                Circle()
                    .fill(Theme.primary)
                    .frame(width: 34, height: 34)
                    .shadow(color: Theme.primary.opacity(0.34), radius: 8, x: 0, y: 5)
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
            }
            .overlay(alignment: .topTrailing) {
                if let badge = uploads.badgeText {
                    Text(badge)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Theme.danger)
                        .clipShape(Capsule())
                        .offset(x: 4, y: -4)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("导入素材")
    }
}

// MARK: - 底部悬浮胶囊标签栏

struct FloatingTabBar: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        HStack(spacing: 0) {
            ForEach(MainTab.allCases, id: \.self) { tab in
                tabButton(tab)
            }
        }
        .padding(6)
        .frame(height: 58)
        .background {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .fill(Color.white.opacity(0.70))
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(Theme.line.opacity(0.9), lineWidth: 1)
        )
        .shadow(color: Theme.ink.opacity(0.18), radius: 18, x: 0, y: 9)
    }

    private func tabButton(_ tab: MainTab) -> some View {
        let active = app.tab == tab
        return Button {
            guard app.tab != tab else { return }
            withAnimation(.easeOut(duration: 0.16)) { app.tab = tab }
        } label: {
            HStack(spacing: 5) {
                TabGlyph(tab: tab, color: active ? .white : Theme.ink2)
                    .frame(width: 20, height: 20)
                Text(tab.rawValue)
                    .font(.system(size: 11.5, weight: active ? .bold : .medium))
                    .lineLimit(1)
            }
            .foregroundColor(active ? .white : Theme.ink2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if active {
                    Capsule(style: .continuous)
                        .fill(Theme.primary)
                        .shadow(color: Theme.primary.opacity(0.30), radius: 6, x: 0, y: 4)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.rawValue)
    }
}

/// 标签栏图标：按设计稿 SVG 1:1 复刻的线性图标（相册 / 地图 / 我的）。
struct TabGlyph: View {
    let tab: MainTab
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 24.0
            let style = StrokeStyle(lineWidth: 1.85 * s, lineCap: .round, lineJoin: .round)
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * s, y: y * s)
            }

            switch tab {
            case .album:
                let rect = Path(
                    roundedRect: CGRect(x: 3.2 * s, y: 4.2 * s, width: 17.6 * s, height: 15.6 * s),
                    cornerRadius: 4.1 * s
                )
                ctx.stroke(rect, with: .color(color), style: style)
                let sun = Path(ellipseIn: CGRect(x: 6.95 * s, y: 7.75 * s, width: 3.1 * s, height: 3.1 * s))
                ctx.fill(sun, with: .color(color))
                var m = Path()
                m.move(to: pt(4.3, 17.3))
                m.addLine(to: pt(8.8, 12.9))
                m.addCurve(to: pt(10.6, 12.9), control1: pt(9.3, 12.4), control2: pt(10.1, 12.4))
                m.addLine(to: pt(13.2, 15.5))
                m.addLine(to: pt(15.1, 13.7))
                m.addCurve(to: pt(16.9, 13.7), control1: pt(15.6, 13.2), control2: pt(16.4, 13.2))
                m.addLine(to: pt(19.7, 16.4))
                ctx.stroke(m, with: .color(color), style: style)

            case .map:
                var pin = Path()
                pin.move(to: pt(12, 21.1))
                pin.addCurve(to: pt(5.3, 10.1), control1: pt(8.4, 17.3), control2: pt(5.3, 13.9))
                pin.addCurve(to: pt(12, 3.4), control1: pt(5.3, 6.4), control2: pt(8.3, 3.4))
                pin.addCurve(to: pt(18.7, 10.1), control1: pt(15.7, 3.4), control2: pt(18.7, 6.4))
                pin.addCurve(to: pt(12, 21.1), control1: pt(18.7, 13.9), control2: pt(15.6, 17.3))
                pin.closeSubpath()
                ctx.stroke(pin, with: .color(color), style: style)
                let dot = Path(ellipseIn: CGRect(x: 9.65 * s, y: 7.55 * s, width: 4.7 * s, height: 4.7 * s))
                ctx.stroke(dot, with: .color(color), style: style)

            case .mine:
                let head = Path(ellipseIn: CGRect(x: 8.25 * s, y: 4.55 * s, width: 7.5 * s, height: 7.5 * s))
                ctx.stroke(head, with: .color(color), style: style)
                var shoulders = Path()
                shoulders.move(to: pt(4.7, 20.1))
                shoulders.addCurve(to: pt(12, 13.95), control1: pt(5.45, 16.2), control2: pt(8.4, 13.95))
                shoulders.addCurve(to: pt(19.3, 20.1), control1: pt(15.6, 13.95), control2: pt(18.55, 16.2))
                ctx.stroke(shoulders, with: .color(color), style: style)
            }
        }
    }
}
