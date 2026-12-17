import SwiftUI

struct MainView: View {
    @EnvironmentObject var app: AppState
    @Namespace private var ns

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            ZStack {
                // 相册页常驻不销毁：切到地图/我的再回来时，列表滚动位置原样保留
                NavigationStack {
                    AlbumView(namespace: ns)
                        .navPageChrome(title: "小包钓点", action: .add)
                }
                .opacity(app.tab == .album ? 1 : 0)
                .allowsHitTesting(app.tab == .album)
                .accessibilityHidden(app.tab != .album)

                switch app.tab {
                case .map:
                    NavigationStack {
                        SpotsMapView(namespace: ns)
                            .navPageChrome(title: "地图", action: .mapSwitch)
                    }
                    .transition(.opacity)
                case .mine:
                    NavigationStack {
                        ProfileTabView()
                            .navPageChrome(title: "我的", action: .none)
                    }
                    .transition(.opacity)
                case .album:
                    EmptyView()
                }
            }
            .zIndex(0)

            if let spot = app.openedSpot {
                SpotDetailView(spot: spot, namespace: ns)
                    .zIndex(20)
                    .transition(.opacity)
            }

            // 方案 1「暖橙经典」：固定白底标签栏 + 顶部细线，选中项浅橙胶囊。
            // 放在最上层但低于详情页（zIndex 20），进入详情时隐藏。
            if app.openedSpot == nil {
                VStack(spacing: 0) {
                    Spacer()
                    ClassicTabBar()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(25)
                .transition(.opacity)
            }

            if let toast = app.toast {
                VStack {
                    Spacer()
                    ToastView(text: toast)
                        .padding(.bottom, 74)
                }
                .zIndex(40)
                .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $app.showUpload) {
            UploadSheet()
        }
        .fullScreenCover(isPresented: $app.showCamera) {
            CameraFlowView()
        }
        .sheet(isPresented: $app.showMembership) {
            NavigationStack {
                MembershipView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { app.showMembership = false }
                        }
                    }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: app.openedSpot?.id)
        .animation(.easeOut(duration: 0.18), value: app.tab)
    }
}

// MARK: - 顶部标题栏（导航栏）

enum NavPageAction {
    case none
    case add
    case mapSwitch
}

extension View {
    /// 三个标签页共用的顶部标题栏：标题居中粗体，右侧是页面操作。
    /// 用系统导航栏承载，滚动时内容会自然地从标题栏下方穿过并被其遮住；
    /// 「我的」里推入二级页时也能保留系统返回按钮。
    func navPageChrome(title: String, action: NavPageAction = .none) -> some View {
        self
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Color.white, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Theme.ink)
                        .kerning(0.3)
                }
                if action != .none {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        switch action {
                        case .add:
                            AddToolbarButton()
                        case .mapSwitch:
                            MapSwitchToolbarButton()
                        case .none:
                            EmptyView()
                        }
                    }
                }
            }
    }
}

/// 右上角圆圈＋：点开是「导入 / 拍照」菜单
@MainActor
struct AddToolbarButton: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var uploads = UploadManager.shared

    var body: some View {
        Menu {
            Button {
                app.showUpload = true
            } label: {
                Label("导入", systemImage: "photo.on.rectangle")
            }
            Button {
                app.showCamera = true
            } label: {
                Label("拍照", systemImage: "camera")
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Theme.primary)
                    .frame(width: 34, height: 34)
                    .shadow(color: Theme.primary.opacity(0.32), radius: 6, x: 0, y: 4)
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
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加")
    }
}

/// 地图页右上角「地图切换」：标准 / 卫星 / 历史影像（会员）
@MainActor
struct MapSwitchToolbarButton: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var membership = MembershipStore.shared

    var body: some View {
        Menu {
            Button {
                app.setMapMode(.standard)
            } label: {
                Label(app.mapMode == .standard ? "标准 ✓" : "标准",
                      systemImage: "map")
            }
            Button {
                app.setMapMode(.satellite)
            } label: {
                Label(app.mapMode == .satellite ? "卫星 ✓" : "卫星",
                      systemImage: "globe.americas.fill")
            }
            Button {
                app.setMapMode(.historical)
            } label: {
                Label(app.mapMode == .historical ? "历史影像 ✓" : "历史影像",
                      systemImage: "crown.fill")
            }
        } label: {
            HStack(spacing: 3) {
                Text("地图切换")
                    .font(.system(size: 13.5, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .opacity(0.75)
            }
            .foregroundColor(Theme.primaryDark)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Theme.chipBg)
            .clipShape(Capsule())
            .frame(height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("地图切换")
    }
}

// MARK: - 方案 1「暖橙经典」底部标签栏

struct ClassicTabBar: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Theme.line)
                .frame(height: 0.7)
            HStack(spacing: 0) {
                ForEach(MainTab.allCases, id: \.self) { tab in
                    tabButton(tab)
                }
            }
            .frame(height: 49)
            .padding(.horizontal, 6)
        }
        .background(
            Color.white
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func tabButton(_ tab: MainTab) -> some View {
        let active = app.tab == tab
        return Button {
            guard app.tab != tab else { return }
            withAnimation(.easeOut(duration: 0.16)) { app.tab = tab }
        } label: {
            VStack(spacing: 2) {
                ZStack {
                    if active {
                        Capsule(style: .continuous)
                            .fill(Theme.chipBg)
                            .frame(width: 54, height: 29)
                    }
                    TabGlyph(tab: tab, color: active ? Theme.primaryDark : Theme.ink2)
                        .frame(width: active ? 21 : 24, height: active ? 21 : 24)
                }
                .frame(width: 54, height: 29)

                Text(tab.rawValue)
                    .font(.system(size: 10.5, weight: active ? .bold : .medium))
                    .foregroundColor(active ? Theme.primaryDark : Theme.ink2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, 2)
            .contentShape(Rectangle())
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
