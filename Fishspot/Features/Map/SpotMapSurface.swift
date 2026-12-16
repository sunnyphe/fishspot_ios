import MapKit
import SwiftUI
import UIKit

/// 地图上的一个钓点标注
final class SpotAnnotation: NSObject, MKAnnotation {
    /// 钓点的稳定标识：本地新建、还没被服务端确认的钓点 id 都是 0，
    /// 用 id 做集合比较会让几个新钓点互相覆盖（选中/高亮/居中全串台）。
    let spotKey: String
    let title: String?
    let subtitle: String?
    let count: Int
    let hasVideo: Bool
    let coordinate: CLLocationCoordinate2D

    init?(spot: Spot, useWGS: Bool = false) {
        guard let c = spot.coordinate else { return nil }
        spotKey = spot.key
        title = spot.name
        subtitle = spot.place
        count = spot.count
        hasVideo = spot.hasVideoFlag
        // 库里存的是 WGS-84；标准/卫星底图是 GCJ-02，需要纠偏；
        // 历史影像本身是 WGS-84 地理瓦片，直接用原坐标，避免错位。
        coordinate = useWGS ? CLLocationCoordinate2D(latitude: c.0, longitude: c.1)
            : ChinaCoord.toMap(lat: c.0, lng: c.1)
    }
}

/// 调整素材坐标时叠在地图上的可拖拽大头针
final class MapAdjustPin: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
    var title: String? { "素材位置" }
}

/// 钓点中心：配合阈值圈告诉用户「再远就要拆成新钓点」
final class MapAdjustCenterPin: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
    var title: String? { "钓点中心" }
}

/// 刚保存成功的大头针：绿色对勾，停 1 秒多再消失
final class MapSavedPin: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
    var title: String? { "已保存" }
}

/// 用 MKMapView 而不是 SwiftUI 的 `Map`：
/// 只有 UIKit 这层能自由切 `mapType`（标准 / 卫星 / 卫星+注记），
/// SwiftUI 的 MapStyle 里 `.hybrid` 要 iOS 17，`.imagery` 又不带注记。
struct SpotMapSurface: UIViewRepresentable {
    let spots: [Spot]
    let selectedKey: String?
    let mapType: MKMapType
    /// 需要居中到某个坐标（从详情页「在地图中查看」、点列表项、或「定位到我」）
    let focus: CLLocationCoordinate2D?
    let focusToken: Int
    /// 居中时铺开的范围（米）：看钓点用 12km，定位到自己用 4km
    var focusSpan: CLLocationDistance = 12000
    /// 只平移、不改缩放：为 true 时走 `setCenter`，
    /// 避免「米数 → 经纬度跨度」来回换算把用户的缩放级别磨掉一点。
    var focusKeepsZoom: Bool = false
    /// 上次离开地图时的中心与缩放：重建地图后先恢复到这里，再叠加本次的居中请求
    var initialCenter: CLLocationCoordinate2D? = nil
    var initialSpan: CLLocationDistance = 12000
    /// 用户拖动/缩放后回写，供下次重建地图时恢复
    var onRegionChange: ((CLLocationCoordinate2D, CLLocationDistance) -> Void)? = nil
    /// 调整素材坐标时，同一张地图上叠加的大头针；nil 表示不在调整态
    var adjustPin: CLLocationCoordinate2D? = nil
    /// 钓点中心，用来画阈值圈
    var adjustCenter: CLLocationCoordinate2D? = nil
    /// 阈值圈半径（米），来自服务端 mergeMeters
    var adjustRadius: CLLocationDistance = 500
    /// 进入调整态时自增一次：只在针不在屏幕内时平移地图（绝不改缩放）
    var adjustFocusToken: Int = 0
    /// 刚保存成功的位置：用「已保存」样式的针多停一会儿，让用户看清它落在哪
    var savedPin: CLLocationCoordinate2D? = nil
    /// 历史影像年份；nil 表示标准/卫星底图
    var historicalYear: Int? = nil
    /// 拖动大头针或点地图都会回这里
    var onAdjustMove: ((CLLocationCoordinate2D) -> Void)? = nil
    let onSelect: (String) -> Void

    /// 历史影像用原始 WGS-84，其余底图用 GCJ-02
    var isHistorical: Bool { historicalYear != nil }

    /// 业务坐标（WGS-84）→ 当前底图坐标
    private func mapCoordinate(lat: Double, lng: Double) -> CLLocationCoordinate2D {
        if isHistorical { return CLLocationCoordinate2D(latitude: lat, longitude: lng) }
        return ChinaCoord.toMap(lat: lat, lng: lng)
    }

    private func mapCoordinate(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        mapCoordinate(lat: c.latitude, lng: c.longitude)
    }

    /// 当前底图坐标 → 业务坐标（WGS-84）
    private func wgsCoordinate(from c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if isHistorical { return c }
        return ChinaCoord.fromMap(c)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let mv = MKMapView(frame: .zero)
        mv.delegate = context.coordinator
        mv.mapType = mapType
        mv.showsCompass = false
        mv.showsScale = false
        mv.isRotateEnabled = false
        mv.isPitchEnabled = false
        // 授权之后地图上会多一个蓝点，配合右下角「定位到我」用；
        // 历史影像与定位蓝点坐标基准不同，隐藏蓝点避免错位
        mv.showsUserLocation = !isHistorical
        mv.pointOfInterestFilter = .excludingAll

        // 调整态下点地图任意位置就挪针（手机上比拖拽好按）
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        mv.addGestureRecognizer(tap)
        return mv
    }

    func updateUIView(_ mv: MKMapView, context: Context) {
        context.coordinator.parent = self

        if mv.mapType != mapType {
            mv.mapType = mapType
        }

        let coordinator = context.coordinator
        // 底图在 标准/卫星（GCJ-02）与 历史影像（WGS-84）之间切换时，
        // 把当前视野中心换算到新坐标系，保证用户看的是同一片地理区域
        if coordinator.lastHistorical != isHistorical {
            let oldCenter = mv.centerCoordinate
            let wgs = coordinator.lastHistorical ? oldCenter : ChinaCoord.fromMap(oldCenter)
            let newCenter = isHistorical ? wgs : ChinaCoord.toMap(wgs)
            coordinator.lastHistorical = isHistorical
            mv.setCenter(newCenter, animated: false)
        }
        if coordinator.lastShowsUserLocation != !isHistorical {
            coordinator.lastShowsUserLocation = !isHistorical
            mv.showsUserLocation = !isHistorical
        }
        coordinator.syncHistoricalOverlay(mv, year: historicalYear)

        // 增量更新标注：只在集合或坐标变化时增删，避免每次选中都重建（重建会闪）
        let want = spots.compactMap { SpotAnnotation(spot: $0, useWGS: isHistorical) }
        let wantKeys = Set(want.map { $0.spotKey })
        let have = mv.annotations.compactMap { $0 as? SpotAnnotation }
        let haveKeys = Set(have.map { $0.spotKey })

        // 素材调坐标后服务端会重算钓点质心（只剩一条素材时甚至整体挪点），
        // key 没变但位置变了——不重建的话标记会停在旧位置，看起来像没保存成功
        let moved = have.contains { old in
            guard let now = want.first(where: { $0.spotKey == old.spotKey }) else { return false }
            return abs(now.coordinate.latitude - old.coordinate.latitude) > 1e-9
                || abs(now.coordinate.longitude - old.coordinate.longitude) > 1e-9
        }

        if wantKeys != haveKeys || moved {
            mv.removeAnnotations(have)
            mv.addAnnotations(want)
        }

        // 首次进入：先恢复上次离开时的视野（缩放不变），没有记录才以第一个钓点为圆心。
        // 这一步必须在「居中目标」之前：新地图的默认 region 是世界范围，
        // 如果先 setCenter，就会把「保持缩放」保持成默认的世界缩放。
        if !coordinator.didCenter {
            coordinator.didCenter = true
            if let c = initialCenter {
                // MapCameraStore 统一存 WGS-84，按当前底图换算后再显示
                let display = mapCoordinate(c)
                mv.setRegion(
                    MKCoordinateRegion(
                        center: display,
                        latitudinalMeters: initialSpan,
                        longitudinalMeters: initialSpan
                    ),
                    animated: false
                )
            } else if let first = want.first {
                mv.setRegion(
                    MKCoordinateRegion(
                        center: first.coordinate,
                        span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)
                    ),
                    animated: false
                )
            }
        }

        // 指定了居中目标就跟着它走（token 变了才执行，避免每次重绘重置视野）
        if let f = focus, coordinator.lastFocusToken != focusToken {
            coordinator.lastFocusToken = focusToken
            coordinator.didCenter = true
            let point = mapCoordinate(f)
            if focusKeepsZoom {
                // 只挪中心：MKMapView 会保留当前（刚恢复的）region 的 span
                mv.setCenter(point, animated: true)
            } else {
                mv.setRegion(
                    MKCoordinateRegion(center: point, latitudinalMeters: focusSpan, longitudinalMeters: focusSpan),
                    animated: true
                )
            }
        }

        // 调整态：在同一张地图上叠加可拖拽大头针、钓点中心与阈值圈
        syncAdjustLayers(mv, coordinator: coordinator)

        // 刚保存成功的位置：绿色对勾针，停一会儿再消失，避免针一撤就像「弹回原处」
        if let sp = savedPin {
            let mapSp = mapCoordinate(sp)
            let cur = coordinator.savedPinAnnotation
            let same = cur.map {
                abs($0.coordinate.latitude - mapSp.latitude) <= 1e-9
                    && abs($0.coordinate.longitude - mapSp.longitude) <= 1e-9
            } ?? false
            if !same {
                if let cur = cur { mv.removeAnnotation(cur) }
                let a = MapSavedPin(coordinate: mapSp)
                coordinator.savedPinAnnotation = a
                mv.addAnnotation(a)
            }
        } else if let a = coordinator.savedPinAnnotation {
            mv.removeAnnotation(a)
            coordinator.savedPinAnnotation = nil
        }

        // 进入调整态时若针落在屏幕外，只平移过去（保持用户当前的缩放级别）
        if let pin = adjustPin, coordinator.lastAdjustFocusToken != adjustFocusToken {
            coordinator.lastAdjustFocusToken = adjustFocusToken
            let mapPin = mapCoordinate(pin)
            let rect = mv.visibleMapRect
            // 中间安全区之外才动，避免刚进来就跳一下
            let safe = rect.insetBy(dx: rect.size.width * 0.06, dy: rect.size.height * 0.14)
            if !safe.contains(MKMapPoint(mapPin)) {
                mv.setCenter(mapPin, animated: true)
            }
        }

        // 选中态高亮（大小与颜色跟随选中）；调整中把钓点标记压暗，别抢大头针的视觉
        for case let ann as SpotAnnotation in mv.annotations {
            guard let v = mv.view(for: ann) as? MKMarkerAnnotationView else { continue }
            let active = ann.spotKey == selectedKey && adjustPin == nil
            v.markerTintColor = active ? UIColor(Theme.primaryDark) : UIColor(Theme.primary)
            v.displayPriority = active ? .required : .defaultHigh
            v.transform = active ? CGAffineTransform(scaleX: 1.15, y: 1.15) : .identity
            v.alpha = adjustPin == nil ? 1 : (ann.spotKey == selectedKey ? 0.0 : 0.35)
        }
    }

    /// 调整态的图层增删都做增量：每帧全删全加会让大头针在拖动时闪烁
    private func syncAdjustLayers(_ mv: MKMapView, coordinator: Coordinator) {
        guard let pin = adjustPin else {
            if let a = coordinator.adjustPinAnnotation {
                mv.removeAnnotation(a)
                coordinator.adjustPinAnnotation = nil
            }
            if let a = coordinator.adjustCenterAnnotation {
                mv.removeAnnotation(a)
                coordinator.adjustCenterAnnotation = nil
            }
            if let c = coordinator.adjustCircle {
                mv.removeOverlay(c)
                coordinator.adjustCircle = nil
            }
            return
        }

        if let ann = coordinator.adjustPinAnnotation {
            // 拖拽过程中回调会回写坐标，差值极小就跳过，避免抖动
            let mapPin = mapCoordinate(pin)
            if abs(ann.coordinate.latitude - mapPin.latitude) > 1e-9
                || abs(ann.coordinate.longitude - mapPin.longitude) > 1e-9 {
                ann.coordinate = mapPin
            }
        } else {
            let ann = MapAdjustPin(coordinate: mapCoordinate(pin))
            coordinator.adjustPinAnnotation = ann
            mv.addAnnotation(ann)
        }

        if let center = adjustCenter {
            let mapCenter = mapCoordinate(center)
            if let ann = coordinator.adjustCenterAnnotation {
                if abs(ann.coordinate.latitude - mapCenter.latitude) > 1e-9
                    || abs(ann.coordinate.longitude - mapCenter.longitude) > 1e-9 {
                    ann.coordinate = mapCenter
                }
            } else {
                let ann = MapAdjustCenterPin(coordinate: mapCenter)
                coordinator.adjustCenterAnnotation = ann
                mv.addAnnotation(ann)
            }
            let needsCircle: Bool
            if let c = coordinator.adjustCircle {
                needsCircle = abs(c.coordinate.latitude - mapCenter.latitude) > 1e-9
                    || abs(c.coordinate.longitude - mapCenter.longitude) > 1e-9
                    || abs(c.radius - max(adjustRadius, 10)) > 0.5
                if needsCircle { mv.removeOverlay(c); coordinator.adjustCircle = nil }
            } else {
                needsCircle = true
            }
            if needsCircle {
                let circle = MKCircle(center: mapCenter, radius: max(adjustRadius, 10))
                coordinator.adjustCircle = circle
                mv.addOverlay(circle)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: SpotMapSurface
        var didCenter = false
        var lastFocusToken = -1
        var lastAdjustFocusToken = -1
        var lastHistorical = false
        var lastShowsUserLocation = true
        var historicalOverlay: HistoricalTileOverlay?
        var adjustPinAnnotation: MapAdjustPin?
        var adjustCenterAnnotation: MapAdjustCenterPin?
        var adjustCircle: MKCircle?
        var savedPinAnnotation: MapSavedPin?

        init(_ parent: SpotMapSurface) {
            self.parent = parent
            self.lastHistorical = parent.isHistorical
            self.lastShowsUserLocation = !parent.isHistorical
        }

        func syncHistoricalOverlay(_ mapView: MKMapView, year: Int?) {
            if let current = historicalOverlay {
                if year == nil || current.year != year {
                    mapView.removeOverlay(current)
                    historicalOverlay = nil
                }
            }
            if let year, historicalOverlay == nil {
                let overlay = HistoricalTileOverlay(year: year)
                historicalOverlay = overlay
                mapView.addOverlay(overlay, level: .aboveLabels)
            }
        }

        /// 用户拖动、缩放（以及程序设置视野）后记下当前中心与米制跨度，
        /// 下次重建地图时按这个恢复。用纬度跨度换算：1° ≈ 111km，够这个用途了。
        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            // 首次布局时 MKMapView 会先报一个默认视野；等 didCenter 之后再回写，
            // 否则可能把用户上次的缩放覆盖成默认值
            guard didCenter else { return }
            let region = mapView.region
            let span = max(region.span.latitudeDelta, region.span.longitudeDelta) * 111_000
            // 统一回写 WGS-84，下次不论从哪种底图进入都能还原到同一片区域
            let centerWGS = parent.isHistorical ? region.center : ChinaCoord.fromMap(region.center)
            parent.onRegionChange?(centerWGS, span)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay is HistoricalTileOverlay {
                return HistoricalTileRenderer(overlay: overlay)
            }
            if let circle = overlay as? MKCircle {
                let r = MKCircleRenderer(circle: circle)
                r.strokeColor = UIColor(Theme.primaryDark).withAlphaComponent(0.7)
                r.fillColor = UIColor(Theme.primary).withAlphaComponent(0.08)
                r.lineWidth = 1.5
                r.lineDashPattern = [6, 5]
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MapSavedPin {
                let id = "map-saved-pin"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                v.annotation = annotation
                v.isDraggable = false
                v.canShowCallout = false
                v.markerTintColor = UIColor(red: 0.18, green: 0.62, blue: 0.36, alpha: 1)
                v.glyphImage = UIImage(systemName: "checkmark")
                v.displayPriority = .required
                return v
            }
            if let p = annotation as? MapAdjustPin {
                let id = "map-adjust-pin"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: p, reuseIdentifier: id)
                v.annotation = p
                v.isDraggable = true
                v.canShowCallout = false
                v.markerTintColor = UIColor(Theme.primaryDark)
                v.glyphImage = UIImage(systemName: "mappin")
                v.displayPriority = .required
                v.alpha = 1
                return v
            }
            if annotation is MapAdjustCenterPin {
                let id = "map-adjust-center"
                let v = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                v.annotation = annotation
                v.isDraggable = false
                v.canShowCallout = false
                v.markerTintColor = UIColor(Theme.ink2)
                v.glyphImage = UIImage(systemName: "scope")
                v.displayPriority = .defaultLow
                return v
            }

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
            mapView.deselectAnnotation(view.annotation, animated: false)
            // 调整中不要再切卡片，否则一个误触点就退出了调整
            guard parent.adjustPin == nil else { return }
            guard let ann = view.annotation as? SpotAnnotation else { return }
            parent.onSelect(ann.spotKey)
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView,
                     didChange newState: MKAnnotationView.DragState,
                     fromOldState oldState: MKAnnotationView.DragState) {
            guard newState == .ending, let p = view.annotation as? MapAdjustPin else { return }
            // 地图给的是当前底图坐标：标准/卫星是 GCJ-02，需要折回 WGS-84；
            // 历史影像本身就是 WGS-84，直接回传
            parent.onAdjustMove?(parent.wgsCoordinate(from: p.coordinate))
        }

        // MARK: - 点地图挪针

        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard parent.adjustPin != nil, let mv = g.view as? MKMapView else { return }
            let onMap = mv.convert(g.location(in: mv), toCoordinateFrom: mv)
            parent.onAdjustMove?(parent.wgsCoordinate(from: onMap))
        }

        /// 点在大头针上交给拖拽，别被单击手势吞掉；不在调整态时干脆不接收
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard parent.adjustPin != nil, let mv = g.view as? MKMapView else { return false }
            var node: UIView? = mv.hitTest(touch.location(in: mv), with: nil)
            while let cur = node {
                if cur is MKAnnotationView { return false }
                node = cur.superview
            }
            return true
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
