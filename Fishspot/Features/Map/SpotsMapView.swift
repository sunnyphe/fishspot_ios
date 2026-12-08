import MapKit
import SwiftUI
import UIKit

struct SpotsMapView: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState

    @State private var selected: Spot?
    /// 底图类型（标准 / 卫星混合），选择记在本地，下次进来保持
    @State private var satellite = UserDefaults.standard.bool(forKey: "fs_mapSatellite")
    @State private var listOpen = false
    /// 让地图居中：token 变化才触发，避免每次重绘都重置视野
    @State private var focusCoordinate: CLLocationCoordinate2D?
    @State private var focusToken = 0
    /// 居中时铺开的范围：看钓点 12km，定位到自己 4km
    @State private var focusSpan: CLLocationDistance = 12000
    @State private var showMapAppChoice = false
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
                selectedID: selected?.id,
                mapType: satellite ? .hybrid : .standard,
                focus: focusCoordinate,
                focusToken: focusToken,
                focusSpan: focusSpan,
                adjustPin: adjust?.pin,
                adjustCenter: adjust?.center,
                adjustRadius: Double(adjust?.mergeMeters ?? 500),
                adjustFocusToken: adjustFocusToken,
                savedPin: savedPin,
                onAdjustMove: { c in
                    guard adjust != nil else { return }
                    updateAdjust { $0.pin = c }
                }
            ) { id in
                guard adjust == nil else { return }
                guard let spot = pinned.first(where: { $0.id == id }) else { return }
                savedPin = nil
                withAnimation(.easeOut(duration: 0.18)) { selected = spot }
            }
            .ignoresSafeArea(edges: .bottom)

            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    layerSwitch
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                if adjust != nil {
                    HStack {
                        Text("拖动大头针，或点地图任意位置")
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.ink2)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                Spacer(minLength: 0)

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
        }
        .confirmationDialog("用哪个地图导航？", isPresented: $showMapAppChoice, titleVisibility: .visible) {
            if let spot = selected, let c = spot.coordinate {
                ForEach(MapApp.allCases) { a in
                    Button(a.title) {
                        MapLauncher.navigate(a, lat: c.0, lng: c.1, name: spot.name)
                    }
                }
            }
            Button("取消", role: .cancel) {}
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
        .onAppear { applyFocusIfNeeded() }
        .onChange(of: app.focusSpotID) { _ in applyFocusIfNeeded() }
        .onChange(of: locator.fixToken) { _ in
            if let c = locator.coordinate { center(on: c) }
        }
        .onChange(of: app.openedSpot?.id) { id in
            // 进详情页就把调整态收掉，回来时不残留一根没保存的针
            if id != nil, adjust != nil { stopAdjust() }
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

    /// 把视野移到某个坐标；顺手收掉旧的选中卡片与列表，免得挡住地图
    /// 入参是 CLLocationManager 的坐标：在大陆它已经是 GCJ-02，
    /// 先折回 WGS-84 再交给地图层（地图层统一做 WGS→GCJ），避免二次偏移。
    private func center(on coordinate: CLLocationCoordinate2D) {
        withAnimation(.easeOut(duration: 0.2)) {
            selected = nil
            listOpen = false
        }
        focusSpan = 4000
        focusCoordinate = ChinaCoord.wgsFromDevice(coordinate)
        focusToken += 1
    }

    /// 详情页点「在地图中查看」时，选中并居中该钓点
    private func applyFocusIfNeeded() {
        guard let id = app.focusSpotID, let spot = app.spots.first(where: { $0.id == id }) else { return }
        selected = spot
        if let c = spot.coordinate {
            focusSpan = 12000
            focusCoordinate = CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
            focusToken += 1
        }
        app.focusSpotID = nil
    }

    // MARK: - 图层切换

    private var layerSwitch: some View {
        HStack(spacing: 2) {
            layerButton("标准", on: !satellite) { setSatellite(false) }
            layerButton("卫星", on: satellite) { setSatellite(true) }
        }
        .padding(3)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
        .shadow(color: Theme.ink.opacity(0.12), radius: 6, x: 0, y: 2)
    }

    private func layerButton(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: on ? .semibold : .regular))
                .foregroundColor(on ? .white : Theme.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(on ? Theme.primary : Color.clear)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func setSatellite(_ on: Bool) {
        guard satellite != on else { return }
        satellite = on
        UserDefaults.standard.set(on, forKey: "fs_mapSatellite")
    }

    // MARK: - 选中卡片

    private func card(_ spot: Spot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath,
                            localPath: spot.items.first?.localPoster)
                    .frame(width: 62, height: 62)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(spot.name)
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(Theme.ink)
                        .lineLimit(1)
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

                if spot.coordinate != nil {
                    Button {
                        showMapAppChoice = true
                    } label: {
                        Image(systemName: "location.north.line")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(Theme.primaryDark)
                            .frame(width: 34, height: 34)
                            .background(Theme.chipBg)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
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
            app.showToast("这个钓点还没有素材")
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
        let keep = spot.id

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
            if let again = app.spots.first(where: { $0.id == keep }) {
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
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(pinned.indices, id: \.self) { i in
                            listRow(pinned[i])
                            Divider().overlay(Theme.line).padding(.leading, 64)
                        }
                        if pinned.isEmpty {
                            Text("还没有钓点，去上传第一处鱼获吧")
                                .font(.system(size: 12.5))
                                .foregroundColor(Theme.ink2)
                                .padding(.vertical, 24)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.12), radius: 10, x: 0, y: -2)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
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
                // 回到看钓点的常规视野（「定位到我」会把跨度压到 4km）
                focusSpan = 12000
                focusCoordinate = CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
                focusToken += 1
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { listOpen = false }
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath,
                                localPath: spot.items.first?.localPoster)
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
                        Text(spot.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Theme.ink)
                            .lineLimit(1)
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

                if selected?.id == spot.id {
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
