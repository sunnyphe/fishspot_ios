import MapKit
import SwiftUI
import UIKit

struct SpotsMapView: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState

    @State private var selected: Spot?
    @State private var listOpen = false
    /// 让地图居中：token 变化才触发，避免每次重绘都重置视野
    @State private var focusCoordinate: CLLocationCoordinate2D?
    @State private var focusToken = 0
    /// 居中时铺开的范围：看钓点 12km，定位到自己 4km
    @State private var focusSpan: CLLocationDistance = 12000
    /// 本次居中是否保持当前缩放（列表点钓点、详情页跳地图都要保持）
    @State private var focusKeepsZoom = false
    /// 在地图卡片上就地调素材坐标：不弹新地图，就用当前这张图
    @State private var adjust: AdjustSession?
    /// 进入调整态时让地图只看一眼针在不在屏幕内，变化才触发一次平移
    @State private var adjustFocusToken = 0
    /// 刚保存成功的位置：地图上留一个绿色对勾针，1.4 秒后自行消失
    @State private var savedPin: CLLocationCoordinate2D?
    @State private var savedPinToken = 0
    /// 定位到我（只有用户点按钮才请求权限）
    @ObservedObject private var locator = UserLocation.shared
    @State private var showLocationAlert = false
    /// 地图实际占用的屏幕区域与底部浮层顶边（全局坐标）：
    /// 选中钓点后把地图中心偏移到浮层上方的可视区域，避免钓点被「钓点分布」面板遮住
    @State private var mapFrame: CGRect = .zero
    @State private var overlayTopY: CGFloat = 0
    /// 最近一次主动居中时间：布局稳定后（遮挡高度变化）据此再校正一次
    @State private var lastFocusAt = Date.distantPast

    private static var bottomSafeAreaInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.safeAreaInsets.bottom ?? 0
    }

    /// 浮层固定高度：定位按钮 52 + 卡片 90 + 面板标题 42 +（展开时搜索 42 + 列表 260）
    private var estimatedOcclusion: CGFloat {
        var height: CGFloat = 52
        if selected != nil, !listOpen { height += 90 }
        height += 42
        if listOpen { height += 42 + 260 }
        return height + ClassicTabBar.contentHeight + Self.bottomSafeAreaInset
    }

    /// 浮层至少会遮住的高度：用来识别布局偏好还没跟上的旧值
    private var minimumOcclusion: CGFloat {
        var height: CGFloat = 52
        if selected != nil, !listOpen { height += 90 }
        height += 42
        if listOpen { height += 42 + 63 }
        return height + ClassicTabBar.contentHeight + Self.bottomSafeAreaInset
    }

    /// 底部浮层从屏幕底部遮住的高度（地图铺满到屏幕底部，含底部安全区）。
    /// 布局测量优先；测量缺失或明显滞后时退回按面板固定高度估算，宁高勿低，
    /// 保证选中的钓点一定落在面板上方的可视区里。
    private var focusBottomInset: CGFloat {
        guard app.openedSpot == nil, adjust == nil else {
            guard mapFrame.height > 0, overlayTopY > 0 else { return 0 }
            return max(0, mapFrame.maxY - overlayTopY)
        }
        let measured: CGFloat = (mapFrame.height > 0 && overlayTopY > 0)
            ? mapFrame.maxY - overlayTopY : 0
        if measured > 0, measured >= minimumOcclusion - 12 {
            return measured
        }
        return max(0, max(measured, estimatedOcclusion))
    }

    private var pinned: [Spot] {
        app.filteredSpots.filter { $0.coordinate != nil }
    }

    private var itemTotal: Int {
        pinned.reduce(0) { $0 + $1.count }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            SpotMapSurface(
                spots: pinned,
                selectedKey: selected?.key,
                mapType: app.mapMode == .satellite ? .hybrid : .standard,
                focus: focusCoordinate,
                focusToken: focusToken,
                focusSpan: focusSpan,
                focusKeepsZoom: focusKeepsZoom,
                focusBottomInset: focusBottomInset,
                initialCenter: MapCameraStore.lastCenter,
                initialSpan: MapCameraStore.lastSpan ?? 12000,
                onRegionChange: { center, span in
                    MapCameraStore.save(center: center, span: span)
                },
                adjustPin: adjust?.pin,
                adjustCenter: adjust?.center,
                adjustRadius: Double(adjust?.mergeMeters ?? 500),
                adjustFocusToken: adjustFocusToken,
                savedPin: savedPin,
                onAdjustMove: { c in
                    guard adjust != nil else { return }
                    updateAdjust { $0.pin = c }
                }
            ) { key in
                guard adjust == nil else { return }
                guard let spot = pinned.first(where: { $0.key == key }) else { return }
                savedPin = nil
                withAnimation(.easeOut(duration: 0.18)) { selected = spot }
            }
            .ignoresSafeArea(edges: .bottom)
            .background(GeometryReader { geo in
                Color.clear.preference(key: MapFrameKey.self, value: geo.frame(in: .global))
            })

            VStack(spacing: 0) {
                Spacer(minLength: 0)

                VStack(spacing: 0) {
                    // 右下角：定位到我（浮在卡片/列表上方，不跟着底部面板走）
                    if app.openedSpot == nil && adjust == nil {
                        HStack {
                            Spacer()
                            locateButton
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                    }

                    if app.openedSpot == nil {
                        if let session = adjust {
                            // 传值 + 闭包回写：面板不持有 Binding，
                            // 退出动画期间 adjust 变成 nil 也不会有强制解包
                            MapAdjustPanel(
                                session: session,
                                onPick: { m in updateAdjust { $0.pick(m) } },
                                onRestore: { updateAdjust { $0.restore() } },
                                onCancel: stopAdjust,
                                onSave: saveAdjust
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else {
                            if let spot = selected, !listOpen {
                                card(spot)
                            }
                            listPanel
                        }
                    }
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: OverlayTopKey.self,
                                           value: geo.frame(in: .global).minY)
                })
            }
            // 底部标签栏内容高 49.7，面板下缘直接贴住标签栏，不留缝
            .padding(.bottom, ClassicTabBar.contentHeight)
        }
        .alert("定位没打开", isPresented: $showLocationAlert) {
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("小包钓点只在地图页定位到你附近。请在「设置 → 隐私与安全性 → 定位服务」里允许小包钓点使用定位。")
        }
        .onPreferenceChange(MapFrameKey.self) { frame in
            // 布局阶段直接改 State 可能被 SwiftUI 丢弃；挪到下一轮 runloop 再写
            DispatchQueue.main.async {
                if abs(frame.minX - mapFrame.minX) > 0.5
                    || abs(frame.minY - mapFrame.minY) > 0.5
                    || abs(frame.width - mapFrame.width) > 0.5
                    || abs(frame.height - mapFrame.height) > 0.5 {
                    mapFrame = frame
                }
            }
        }
        .onPreferenceChange(OverlayTopKey.self) { top in
            DispatchQueue.main.async {
                if abs(top - overlayTopY) > 0.5 { overlayTopY = top }
            }
        }
        .onChange(of: focusBottomInset) { _ in
            // 刚选完钓点时，面板展开/收起会让遮挡高度晚一帧变化；
            // 布局稳定后强制重新居中一次，否则会停在旧位置被面板挡住。
            guard focusCoordinate != nil,
                  Date().timeIntervalSince(lastFocusAt) < 2.5 else { return }
            lastFocusAt = Date()
            focusToken += 1
        }
        .onAppear {
            applyFocusIfNeeded()
            #if DEBUG
            if ProcessInfo.processInfo.environment["FS_SHOT"] == "map", selected == nil {
                selected = pinned.first
            }
            #endif
        }
        .onChange(of: app.focusSpotKey) { _ in applyFocusIfNeeded() }
        .onChange(of: locator.fixToken) { _ in
            if let c = locator.coordinate { center(on: c) }
        }
        .onChange(of: app.openedSpot?.key) { key in
            // 进详情页就把调整态收掉，回来时不残留一根没保存的针
            if key != nil, adjust != nil { stopAdjust() }
        }
        .onChange(of: app.spots) { list in
            // 同步/上传完成会整批换掉 spots：选中卡片跟着换成同一条的最新版本，
            // 否则封面、素材数会停在打开地图那一刻
            guard let key = selected?.key else { return }
            selected = list.first(where: { $0.key == key })
        }
    }

    // MARK: - 定位到我

    private var locateButton: some View {
        Button {
            locateMe()
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white)
                    .frame(width: 42, height: 42)
                    .shadow(color: Theme.ink.opacity(0.18), radius: 8, x: 0, y: 3)
                if locator.locating {
                    ProgressView()
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: locator.denied ? "location.slash" : "location.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(locator.denied ? Theme.ink2 : Theme.primaryDark)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("定位到我的位置")
    }

    private func locateMe() {
        if locator.denied {
            showLocationAlert = true
            return
        }
        if let c = locator.coordinate {
            center(on: c)
        } else {
            locator.request()
        }
    }

    /// 把视野移到某个坐标；顺手收掉旧的选中卡片与列表，免得挡住地图。
    /// 入参是 CLLocationManager 的坐标（WGS-84），交给地图层统一做 WGS→GCJ。
    private func center(on coordinate: CLLocationCoordinate2D) {
        withAnimation(.easeOut(duration: 0.2)) {
            selected = nil
            listOpen = false
        }
        // CLLocationManager 返回的就是 WGS-84；地图层会统一转成 GCJ-02 显示
        requestFocus(on: coordinate, keepsZoom: false, span: 4000)
    }

    /// 记录一次居中请求并更新时间戳，布局变化时据此再次校正
    private func requestFocus(on coordinate: CLLocationCoordinate2D,
                              keepsZoom: Bool, span: CLLocationDistance) {
        focusKeepsZoom = keepsZoom
        focusSpan = span
        focusCoordinate = coordinate
        lastFocusAt = Date()
        focusToken += 1
    }

    /// 详情页点「在地图中查看」时，选中并居中该钓点
    private func applyFocusIfNeeded() {
        guard let key = app.focusSpotKey,
              let spot = app.spots.first(where: { $0.key == key }) else { return }
        selected = spot
        if let c = spot.coordinate {
            // 有历史视野就只挪中心、完全不动缩放；从没打开过地图才给一个近景。
            requestFocus(on: CLLocationCoordinate2D(latitude: c.0, longitude: c.1),
                         keepsZoom: MapCameraStore.lastSpan != nil,
                         span: MapCameraStore.focusSpan)
        }
        app.focusSpotKey = nil
    }

    // MARK: - 选中卡片

    private func card(_ spot: Spot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath,
                            localPath: spot.items.first?.localPoster,
                            rotation: spot.items.first?.rotation,
                            flip: spot.items.first?.flip)
                    .frame(width: 62, height: 62)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    SpotNameLabel(name: spot.name,
                                  isQuerying: app.isNamingSpot(spot),
                                  font: .system(size: 14.5, weight: .bold),
                                  color: Theme.ink,
                                  statusColor: Theme.ink2,
                                  lineLimit: 1)
                    Text("\(spot.count) 项 · \(spot.speciesList.prefix(2).joined(separator: " / "))")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.ink2)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                // 发现某个钓点的照片/视频位置不对，就地调，视野不离开当前地图
                if !spot.items.isEmpty {
                    Button {
                        startAdjust(spot)
                    } label: {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(Theme.primaryDark)
                            .frame(width: 34, height: 34)
                            .background(Theme.chipBg)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("调整素材坐标")
                }

                if let c = spot.coordinate {
                    MapAppChoiceButton(lat: c.0, lng: c.1, name: spot.name) {
                        Image(systemName: "location.north.line")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(Theme.primaryDark)
                            .frame(width: 34, height: 34)
                            .background(Theme.chipBg)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("导航")
                }
            }
            .padding(10)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    app.openedSpot = spot
                }
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.14), radius: 12, x: 0, y: 6)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    // MARK: - 就地调整素材坐标

    /// 进入调整态：不新开地图、也不改缩放，视野完全交给用户
    private func startAdjust(_ spot: Spot) {
        guard let session = AdjustSession(spot: spot) else {
            // 本地待上传的素材还没有服务端记录，改坐标无处可落；
            // 说清楚原因，别让用户以为是「这个钓点没有素材」
            app.showToast(spot.items.isEmpty
                          ? "这个钓点还没有素材"
                          : "素材还在上传，传完才能调整坐标")
            return
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            adjust = session
            selected = spot
            listOpen = false
            savedPin = nil
        }
        // 只在针跑到屏幕外时做一次平移（不动跨度），视野本身不缩放
        adjustFocusToken += 1
    }

    /// 面板是值语义的：改完整体写回，面板不持有 Binding
    private func updateAdjust(_ body: (inout AdjustSession) -> Void) {
        guard var s = adjust else { return }
        body(&s)
        adjust = s
    }

    private func stopAdjust() {
        guard adjust != nil else { return }
        withAnimation(.easeOut(duration: 0.2)) { adjust = nil }
    }

    private func saveAdjust() {
        guard let session = adjust, !session.saving else { return }
        updateAdjust { $0.saving = true }

        let spot = session.spot
        let media = session.current
        let pin = session.pin
        let keep = spot.key

        Task {
            let r = await MediaPositionSave.run(media: media, pin: pin, spot: spot, app: app)
            app.showToast(r.message)
            guard r.ok else {
                // 没落地就别退出，让用户在同一张图上重试
                updateAdjust { $0.saving = false }
                return
            }
            stopAdjust()
            // 针不立刻撤：换成绿色对勾停在保存后的位置上，用户能确认它落在哪，
            // 否则针一消失、钓点标记原位浮现，看起来就像「白调了」
            savedPin = pin
            savedPinToken += 1
            let token = savedPinToken
            Task {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard savedPinToken == token else { return }
                withAnimation(.easeOut(duration: 0.25)) { savedPin = nil }
            }
            // 坐标变了甚至拆出了新钓点，卡片要指向刷新后的同一条
            if let again = app.spots.first(where: { $0.key == keep }) {
                selected = again
            } else {
                selected = nil
            }
        }
    }

    // MARK: - 钓点列表（对应网页侧栏）

    private var listPanel: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { listOpen.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: listOpen ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Theme.ink2)
                    Text("钓点分布（\(pinned.count) 处）")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Theme.ink)
                    Spacer()
                    Text("\(itemTotal) 项")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.ink2)
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if listOpen {
                searchRow
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(pinned, id: \.key) { spot in
                                listRow(spot)
                                    .id(spot.key)
                                Divider().overlay(Theme.line).padding(.leading, 64)
                            }
                            if pinned.isEmpty {
                                Text("还没有钓点，去导入第一处素材吧")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(Theme.ink2)
                                    .padding(.vertical, 24)
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                    // 打开列表时滚到当前选中的相册；列表本身是懒加载的，
                    // 等一帧再滚，否则靠后的行还没有 id 可定位。
                    .onAppear { scrollListToSelected(proxy) }
                    .onChange(of: selected?.key) { _ in scrollListToSelected(proxy) }
                }
            }
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.12), radius: 10, x: 0, y: -2)
        .padding(.horizontal, 10)
    }

    /// 「钓点分布」展开后，把当前选中的相册滚到列表中间。
    /// 选中项可能被搜索过滤掉，`scrollTo` 找不到 id 时什么也不做。
    private func scrollListToSelected(_ proxy: ScrollViewProxy) {
        guard let key = selected?.key,
              pinned.contains(where: { $0.key == key }) else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo(key, anchor: .center)
            }
        }
    }

    private var searchRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.ink2.opacity(0.7))
                TextField("搜索钓点", text: $app.query)
                    .font(.system(size: 13))
                    .submitLabel(.search)
                if !app.query.isEmpty {
                    Button {
                        app.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.ink2.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                app.filter = (app.filter == "星标") ? "全部" : "星标"
            } label: {
                Image(systemName: app.filter == "星标" ? "star.fill" : "star")
                    .font(.system(size: 13))
                    .foregroundColor(app.filter == "星标" ? .white : Theme.ink2)
                    .frame(width: 34, height: 34)
                    .background(app.filter == "星标" ? Theme.primary : Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func listRow(_ spot: Spot) -> some View {
        Button {
            selected = spot
            savedPin = nil
            if let c = spot.coordinate {
                // 只平移，不改缩放：setCenter 会原样保留用户当前的缩放级别。
                // 之前固定成 12km，会把用户调好的视野又拉远。
                requestFocus(on: CLLocationCoordinate2D(latitude: c.0, longitude: c.1),
                             keepsZoom: true, span: focusSpan)
            }
            // 保持在「钓点分布」展开状态：连续切换钓点时卡片不能折叠
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath,
                                localPath: spot.items.first?.localPoster,
                                rotation: spot.items.first?.rotation,
                                flip: spot.items.first?.flip)
                        .frame(width: 46, height: 46)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    if spot.hasVideoFlag {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.white)
                            .padding(4)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        if spot.isStarred {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                                .foregroundColor(Theme.accent)
                        }
                        SpotNameLabel(name: spot.name,
                                      isQuerying: app.isNamingSpot(spot),
                                      font: .system(size: 13.5, weight: .semibold),
                                      color: Theme.ink,
                                      statusColor: Theme.ink2,
                                      lineLimit: 1)
                        Text("\(spot.count) 项")
                            .font(.system(size: 9.5))
                            .foregroundColor(Theme.ink2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Theme.chipBg)
                            .clipShape(Capsule())
                    }
                    Text("\(spot.speciesList.prefix(3).joined(separator: " · "))　\(shortTime(spot.latest))")
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ink2)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if selected?.key == spot.key {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.primary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func shortTime(_ t: String?) -> String {
        guard let t = t, t.count >= 16 else { return "" }
        let start = t.index(t.startIndex, offsetBy: 5)
        let end = t.index(t.startIndex, offsetBy: 16)
        return String(t[start..<end])
    }
}


/// 地图区域在屏幕上的位置（全局坐标）
private struct MapFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

/// 底部浮层（定位按钮 + 卡片 / 钓点分布 / 坐标调整面板）的顶边 y 坐标
private struct OverlayTopKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
