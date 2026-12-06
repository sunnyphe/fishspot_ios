import MapKit
import SwiftUI
import UIKit

/// 地图上的一个钓点标注
final class SpotAnnotation: NSObject, MKAnnotation {
    let spotID: Int
    let title: String?
    let subtitle: String?
    let count: Int
    let hasVideo: Bool
    let coordinate: CLLocationCoordinate2D

    init?(spot: Spot) {
        guard let c = spot.coordinate else { return nil }
        spotID = spot.id
        title = spot.name
        subtitle = spot.place
        count = spot.count
        hasVideo = spot.hasVideoFlag
        coordinate = CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
    }
}

/// 用 MKMapView 而不是 SwiftUI 的 `Map`：
/// 只有 UIKit 这层能自由切 `mapType`（标准 / 卫星 / 卫星+注记），
/// SwiftUI 的 MapStyle 里 `.hybrid` 要 iOS 17，`.imagery` 又不带注记。
struct SpotMapSurface: UIViewRepresentable {
    let spots: [Spot]
    let selectedID: Int?
    let mapType: MKMapType
    /// 需要居中到某个坐标（从详情页「在地图中查看」、点列表项、或「定位到我」）
    let focus: CLLocationCoordinate2D?
    let focusToken: Int
    /// 居中时铺开的范围（米）：看钓点用 12km，定位到自己用 4km
    var focusSpan: CLLocationDistance = 12000
    let onSelect: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let mv = MKMapView(frame: .zero)
        mv.delegate = context.coordinator
        mv.mapType = mapType
        mv.showsCompass = false
        mv.showsScale = false
        mv.isRotateEnabled = false
        mv.isPitchEnabled = false
        // 授权之后地图上会多一个蓝点，配合右下角「定位到我」用
        mv.showsUserLocation = true
        mv.pointOfInterestFilter = .excludingAll
        return mv
    }

    func updateUIView(_ mv: MKMapView, context: Context) {
        context.coordinator.parent = self

        if mv.mapType != mapType {
            mv.mapType = mapType
        }

        // 增量更新标注：只在集合变化时增删，避免每次选中都重建（重建会闪）
        let want = spots.compactMap { SpotAnnotation(spot: $0) }
        let wantIDs = Set(want.map { $0.spotID })
        let have = mv.annotations.compactMap { $0 as? SpotAnnotation }
        let haveIDs = Set(have.map { $0.spotID })

        if wantIDs != haveIDs {
            mv.removeAnnotations(have)
            mv.addAnnotations(want)
        }

        // 指定了居中目标就跟着它走（token 变了才执行，避免每次重绘重置视野）
        if let f = focus, context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            context.coordinator.didCenter = true
            mv.setRegion(
                MKCoordinateRegion(center: f, latitudinalMeters: focusSpan, longitudinalMeters: focusSpan),
                animated: true
            )
        }

        // 首次进入：以第一个有坐标的钓点为圆心
        if !context.coordinator.didCenter, let first = want.first {
            context.coordinator.didCenter = true
            mv.setRegion(
                MKCoordinateRegion(
                    center: first.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)
                ),
                animated: false
            )
        }

        // 选中态高亮（大小与颜色跟随选中）
        for case let ann as SpotAnnotation in mv.annotations {
            guard let v = mv.view(for: ann) as? MKMarkerAnnotationView else { continue }
            let active = ann.spotID == selectedID
            v.markerTintColor = active ? UIColor(Theme.primaryDark) : UIColor(Theme.primary)
            v.displayPriority = active ? .required : .defaultHigh
            v.transform = active ? CGAffineTransform(scaleX: 1.15, y: 1.15) : .identity
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: SpotMapSurface
        var didCenter = false
        var lastFocusToken = -1

        init(_ parent: SpotMapSurface) {
            self.parent = parent
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let ann = annotation as? SpotAnnotation else { return nil }
            let id = "spot-marker"
            let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: ann, reuseIdentifier: id)
            v.annotation = ann
            v.canShowCallout = false
            v.markerTintColor = UIColor(Theme.primary)
            // 用素材条数当标记文字，和网页 pin 上的「12 ▶」同一个信息量
            v.glyphText = "\(ann.count)" + (ann.hasVideo ? "▶" : "")
            v.glyphTintColor = .white
            v.titleVisibility = .hidden
            v.subtitleVisibility = .hidden
            v.displayPriority = .defaultHigh
            return v
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let ann = view.annotation as? SpotAnnotation else { return }
            parent.onSelect(ann.spotID)
            mapView.deselectAnnotation(view.annotation, animated: false)
        }
    }
}
