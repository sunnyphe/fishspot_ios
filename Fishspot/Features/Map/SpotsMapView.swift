import MapKit
import SwiftUI

struct SpotsMapView: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState

    @State private var selected: Spot?
    /// 底图类型（标准 / 卫星混合），选择记在本地，下次进来保持
    @State private var satellite = UserDefaults.standard.bool(forKey: "fs_mapSatellite")

    private var pinned: [Spot] {
        app.filteredSpots.filter { $0.coordinate != nil }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            SpotMapSurface(
                spots: pinned,
                selectedID: selected?.id,
                mapType: satellite ? .hybrid : .standard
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
                    VStack(spacing: 0) {
                        if let spot = selected {
                            card(spot)
                        }
                        Text("\(pinned.count) 个钓点")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.ink2)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.9))
                            .clipShape(Capsule())
                            .padding(.bottom, 10)
                    }
                }
            }
        }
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
        HStack(spacing: 10) {
            RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath)
                .frame(width: 64, height: 64)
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

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.ink2.opacity(0.5))
        }
        .padding(10)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.14), radius: 12, x: 0, y: 6)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .onTapGesture {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                app.openedSpot = spot
            }
        }
    }
}
