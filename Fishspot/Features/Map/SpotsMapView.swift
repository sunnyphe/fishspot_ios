import MapKit
import SwiftUI

struct SpotsMapView: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState

    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 30.2741, longitude: 120.1551),
        span: MKCoordinateSpan(latitudeDelta: 0.9, longitudeDelta: 0.9)
    )
    @State private var selected: Spot?
    @State private var didCenter = false

    private var pinned: [Spot] {
        app.filteredSpots.filter { $0.coordinate != nil }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Map(coordinateRegion: $region, annotationItems: pinned) { spot in
                MapAnnotation(coordinate: coordinate(of: spot)) {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { selected = spot }
                    } label: {
                        marker(active: selected?.id == spot.id)
                    }
                    .buttonStyle(.plain)
                }
            }
            .ignoresSafeArea(edges: .bottom)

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
        .onAppear {
            guard !didCenter, let first = pinned.first, let c = first.coordinate else { return }
            didCenter = true
            region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: c.0, longitude: c.1),
                span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)
            )
        }
    }

    private func coordinate(of spot: Spot) -> CLLocationCoordinate2D {
        let c = spot.coordinate ?? (30.2741, 120.1551)
        return CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
    }

    private func marker(active: Bool) -> some View {
        ZStack {
            Circle()
                .fill(active ? Theme.primaryDark : Theme.primary)
                .frame(width: active ? 38 : 32, height: active ? 38 : 32)
                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                .shadow(color: Theme.ink.opacity(0.25), radius: 4, x: 0, y: 2)
            Image(systemName: "fish.fill")
                .font(.system(size: active ? 16 : 13, weight: .semibold))
                .foregroundColor(.white)
        }
    }

    private func card(_ spot: Spot) -> some View {
        HStack(spacing: 10) {
            RemoteImage(url: APIClient.shared.mediaURL(spot.coverUrl))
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
