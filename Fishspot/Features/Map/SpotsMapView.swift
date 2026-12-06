import MapKit
import SwiftUI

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
    @State private var showMapAppChoice = false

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
                focusToken: focusToken
            ) { id in
                guard let spot = pinned.first(where: { $0.id == id }) else { return }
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

                Spacer(minLength: 0)

                if app.openedSpot == nil {
                    if let spot = selected, !listOpen {
                        card(spot)
                    }
                    listPanel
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
        .onAppear { applyFocusIfNeeded() }
        .onChange(of: app.focusSpotID) { _ in applyFocusIfNeeded() }
    }

    /// 详情页点「在地图中查看」时，选中并居中该钓点
    private func applyFocusIfNeeded() {
        guard let id = app.focusSpotID, let spot = app.spots.first(where: { $0.id == id }) else { return }
        selected = spot
        if let c = spot.coordinate {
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
            if let c = spot.coordinate {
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
