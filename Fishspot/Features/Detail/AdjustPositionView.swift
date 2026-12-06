import MapKit
import SwiftUI
import UIKit

/// 微调素材坐标：GPS 漂移时把大头针拖回真实位置。
/// 服务端按「离钓点中心超过阈值就拆分新钓点」处理，这里要把距离实时显示出来，
/// 否则用户拖完发现相册被拆成两个会很困惑。
struct AdjustPositionView: View {
    let spot: Spot
    let media: MediaItem

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var pin: CLLocationCoordinate2D
    @State private var saving = false

    init(spot: Spot, media: MediaItem) {
        self.spot = spot
        self.media = media
        let lat = media.lat ?? spot.lat ?? 0
        let lng = media.lng ?? spot.lng ?? 0
        _pin = State(initialValue: CLLocationCoordinate2D(latitude: lat, longitude: lng))
    }

    private var center: CLLocationCoordinate2D? {
        guard let c = spot.coordinate else { return nil }
        return CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
    }

    private var distance: Int {
        guard let c = center else { return 0 }
        let a = CLLocation(latitude: c.latitude, longitude: c.longitude)
        let b = CLLocation(latitude: pin.latitude, longitude: pin.longitude)
        return Int(a.distance(from: b).rounded())
    }

    /// 拆分阈值在服务端配置里，默认 150 米；这里按 150 米提示，
    /// 实际是否拆分以服务端返回为准（保存后会重新拉一次钓点）。
    private let mergeHint = 150

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    AdjustMap(center: center, pin: pin) { c in
                        pin = c
                    }
                    .ignoresSafeArea(edges: .bottom)

                    Text("拖动大头针到素材真实位置")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.ink2)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .padding(.bottom, 12)
                }

                VStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: distance > mergeHint ? "exclamationmark.triangle.fill" : "location.fill")
                            .font(.system(size: 12))
                            .foregroundColor(distance > mergeHint ? Theme.danger : Theme.primary)
                        Text(distance > mergeHint
                             ? "距钓点中心 \(distance) 米，保存后会拆分到新钓点"
                             : "距钓点中心 \(distance) 米，仍在同一钓点内")
                            .font(.system(size: 12))
                            .foregroundColor(distance > mergeHint ? Theme.danger : Theme.ink2)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 10) {
                        Button {
                            if let la = media.lat, let ln = media.lng {
                                pin = CLLocationCoordinate2D(latitude: la, longitude: ln)
                            } else if let c = center {
                                pin = c
                            }
                        } label: {
                            Text("恢复原坐标")
                                .font(.system(size: 13.5))
                                .foregroundColor(Theme.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(Theme.chipBg)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            Task { await save() }
                        } label: {
                            HStack(spacing: 6) {
                                if saving { ProgressView().tint(.white).scaleEffect(0.75) }
                                Text(saving ? "保存中…" : "保存位置")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(Theme.primary)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(saving)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .background(Color.white)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("微调位置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.ink2)
                }
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let target = ["lat": pin.latitude, "lng": pin.longitude]

        // 本地优先：先落本地队列，界面立刻按新坐标算距离；断网也不会丢
        var queued = false
        if let uuid = media.uuid, !uuid.isEmpty {
            _ = SyncService.shared.localUpdateMedia(uuid: uuid, fields: target)
            app.applySyncResult()
            queued = true
        }

        do {
            let r: MoveMediaResponse = try await APIClient.shared.patch("/api/media/\(media.id)", json: target)
            await app.loadSpots()
            await app.refreshSpot(spot.id)
            app.showToast(r.split == true ? "超出范围，已拆分到新钓点" : "位置已保存")
            dismiss()
        } catch {
            if queued {
                // 服务端暂时不可达：本地已保存，等同步时补上行
                app.showToast("已保存到本地，联网后自动同步")
                Task { await SyncService.shared.syncNow(); app.applySyncResult() }
                dismiss()
            } else {
                app.showToast(error.localizedDescription)
            }
        }
    }
}

// MARK: - 地图

private final class AdjustPin: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
    var title: String? { "素材位置" }
}

private final class CenterPin: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
    var title: String? { "钓点中心" }
}

private struct AdjustMap: UIViewRepresentable {
    let center: CLLocationCoordinate2D?
    let pin: CLLocationCoordinate2D
    let onMove: (CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let mv = MKMapView()
        mv.delegate = context.coordinator
        mv.showsCompass = false
        mv.isRotateEnabled = false
        mv.isPitchEnabled = false
        mv.mapType = .standard

        if let c = center {
            mv.addAnnotation(CenterPin(coordinate: c))
            mv.addAnnotation(AdjustPin(coordinate: pin))
            mv.setRegion(
                MKCoordinateRegion(center: c, latitudinalMeters: 900, longitudinalMeters: 900),
                animated: false
            )
        } else {
            mv.addAnnotation(AdjustPin(coordinate: pin))
            mv.setRegion(
                MKCoordinateRegion(center: pin, latitudinalMeters: 900, longitudinalMeters: 900),
                animated: false
            )
        }
        context.coordinator.didSetup = true
        return mv
    }

    func updateUIView(_ mv: MKMapView, context: Context) {
        context.coordinator.parent = self
        // 外部改了 pin（恢复原坐标）时同步到地图，拖动过程中不回写，避免抖动
        for case let ann as AdjustPin in mv.annotations {
            if abs(ann.coordinate.latitude - pin.latitude) > 1e-9
                || abs(ann.coordinate.longitude - pin.longitude) > 1e-9 {
                ann.coordinate = pin
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: AdjustMap
        var didSetup = false

        init(_ parent: AdjustMap) {
            self.parent = parent
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let p = annotation as? AdjustPin {
                let id = "adjust-pin"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: p, reuseIdentifier: id)
                v.annotation = p
                v.isDraggable = true
                v.canShowCallout = false
                v.markerTintColor = UIColor(Theme.primary)
                v.glyphImage = UIImage(systemName: "mappin")
                v.displayPriority = .required
                return v
            }
            if annotation is CenterPin {
                let id = "center-pin"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                v.annotation = annotation
                v.canShowCallout = false
                v.isDraggable = false
                v.markerTintColor = UIColor(Theme.ink2)
                v.glyphImage = UIImage(systemName: "scope")
                v.displayPriority = .defaultLow
                return v
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView,
                     didChange newState: MKAnnotationView.DragState,
                     fromOldState oldState: MKAnnotationView.DragState) {
            guard newState == .ending, let p = view.annotation as? AdjustPin else { return }
            parent.onMove(p.coordinate)
        }
    }
}
