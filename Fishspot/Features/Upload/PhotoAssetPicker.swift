import AVFoundation
import AVKit
import Combine
import Photos
import SwiftUI
import UIKit

/// 系统相册资源 ↔ App 内素材 uuid 的映射，用来在再次导入时按「唯一编号」识别已有素材。
/// 存在 Application Support/FishspotSync/imported-assets.json，和同步快照同级。
final class AssetIdentityStore {
    static let shared = AssetIdentityStore()

    private let lock = NSLock()
    private var map: [String: String] = [:]
    private let url: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("FishspotSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("imported-assets.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            map = decoded
        }
    }

    func all() -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        return map
    }

    func register(assetId: String, mediaUuid: String) {
        guard !assetId.isEmpty, !mediaUuid.isEmpty else { return }
        lock.lock()
        let old = map[assetId]
        if old != mediaUuid {
            map[assetId] = mediaUuid
            let snapshot = map
            lock.unlock()
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        } else {
            lock.unlock()
        }
    }
}

/// 当前 App 里已经存在的素材索引：已同步到本地的、本地模式保存的、队列里还没传完的。
struct ExistingMediaIndex {
    let mediaUuids: Set<String>
    let assetMap: [String: String]
    let plainNames: Set<String>

    init(spots: [Spot], tasks: [UploadTask]) {
        var uuids = Set<String>()
        var names = Set<String>()
        for s in spots {
            for m in s.items {
                if let u = m.uuid, !u.isEmpty { uuids.insert(u) }
                if let t = m.title, !t.isEmpty { names.insert(MediaImporter.plainName(t)) }
            }
        }
        for t in tasks where t.status != .failed {
            if let u = t.mediaUuid, !u.isEmpty { uuids.insert(u) }
            let n = MediaImporter.plainName(t.displayName)
            if !n.isEmpty { names.insert(n) }
        }
        self.mediaUuids = uuids
        self.assetMap = AssetIdentityStore.shared.all()
        self.plainNames = names
    }

    func isExisting(assetId: String) -> Bool {
        guard let uuid = assetMap[assetId], !uuid.isEmpty else { return false }
        return mediaUuids.contains(uuid)
    }
}

@MainActor
final class PhotoPickerModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var assets: [PHAsset] = []
    @Published private(set) var selectedIds: Set<String> = []
    @Published private(set) var selectedOrder: [String] = []
    @Published private(set) var existingIds: Set<String> = []
    @Published private(set) var loading = true
    @Published private(set) var denied = false
    @Published private(set) var existingVersion = 0

    private let imageManager = PHCachingImageManager()
    private let thumbCache = NSCache<NSString, UIImage>()
    private var index = ExistingMediaIndex(spots: [], tasks: [])
    private var pendingNameChecks = Set<String>()
    private var nameResolved = Set<String>()
    private var started = false
    private var observing = false

    override init() {
        super.init()
        // 缩略图缓存只保留适量：一次导入上百条时缓存太大也会把内存顶爆
        thumbCache.countLimit = 180
        thumbCache.totalCostLimit = 64 * 1024 * 1024
        imageManager.allowsCachingHighQualityImages = false
    }

    deinit {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    func start() {
        guard !started else { return }
        started = true
        if !observing {
            observing = true
            PHPhotoLibrary.shared().register(self)
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            loading = true
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] st in
                DispatchQueue.main.async {
                    self?.applyAuth(st)
                }
            }
        } else {
            applyAuth(status)
        }
    }

    private func applyAuth(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized, .limited:
            denied = false
            fetchAssets()
        case .denied, .restricted:
            denied = true
            loading = false
            assets = []
        default:
            loading = false
        }
    }

    private func fetchAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue,
                                        PHAssetMediaType.video.rawValue)
        let result = PHAsset.fetchAssets(with: options)
        var list: [PHAsset] = []
        list.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        assets = list
        loading = false
        recomputeExisting()
    }

    func refreshExisting(spots: [Spot], tasks: [UploadTask]) {
        index = ExistingMediaIndex(spots: spots, tasks: tasks)
        recomputeExisting()
    }

    private func recomputeExisting() {
        var found = Set<String>()
        for asset in assets {
            if index.isExisting(assetId: asset.localIdentifier) {
                found.insert(asset.localIdentifier)
            }
        }
        // 保留已经通过文件名兜底确认过的项，避免重复计算时闪回可勾选
        found.formUnion(existingIds)
        if found != existingIds {
            existingIds = found
            existingVersion += 1
        }
        // 已存在的素材自动从当前勾选里移除
        let keptOrder = selectedOrder.filter { !found.contains($0) }
        if keptOrder.count != selectedOrder.count {
            selectedOrder = keptOrder
            selectedIds = Set(keptOrder)
        }
    }

    func isExisting(_ asset: PHAsset) -> Bool {
        existingIds.contains(asset.localIdentifier)
    }

    func isSelected(_ asset: PHAsset) -> Bool {
        selectedIds.contains(asset.localIdentifier)
    }

    var selectedCount: Int { selectedIds.count }

    func selectedAssets() -> [PHAsset] {
        let wanted = Set(selectedIds)
        return assets.filter { wanted.contains($0.localIdentifier) }
    }

    func toggle(_ asset: PHAsset) {
        guard !isExisting(asset) else { return }
        setSelected(asset, !isSelected(asset))
    }

    func setSelected(_ asset: PHAsset, _ on: Bool) {
        guard !isExisting(asset) else { return }
        let id = asset.localIdentifier
        var order = selectedOrder
        if on {
            if !selectedIds.contains(id) {
                order.append(id)
            }
        } else {
            order.removeAll { $0 == id }
        }
        selectedOrder = order
        selectedIds = Set(order)
    }

    func clearSelection() {
        selectedOrder = []
        selectedIds = []
    }

    /// 滑动选择：起点与终点按「从左到右、从上到下」的线性编号，
    /// 选中/取消这一段编号内的全部素材；范围外的勾选状态保持拖选开始前的样子。
    func applyDragRange(baseOrder: [String], baseIds: Set<String>,
                        range: ClosedRange<Int>, select: Bool) {
        let low = max(0, range.lowerBound)
        let high = min(assets.count - 1, range.upperBound)
        guard low <= high else { return }

        var order = baseOrder.filter { !isExistingId($0) }
        var set = Set(order)
        if select {
            var added: [(index: Int, id: String)] = []
            for i in low...high {
                let a = assets[i]
                guard !isExisting(a) else { continue }
                let id = a.localIdentifier
                if !set.contains(id) {
                    set.insert(id)
                    added.append((i, id))
                }
            }
            added.sort { $0.index < $1.index }
            order.append(contentsOf: added.map(\.id))
        } else {
            var removed = Set<String>()
            for i in low...high {
                let a = assets[i]
                if !isExisting(a) { removed.insert(a.localIdentifier) }
            }
            order.removeAll { removed.contains($0) }
            set.subtract(removed)
        }
        guard set != selectedIds || order != selectedOrder else { return }
        selectedOrder = order
        selectedIds = set
    }

    private func isExistingId(_ id: String) -> Bool {
        existingIds.contains(id)
    }

    /// 批量修改勾选状态：一次拖选会扫过很多格，合并成一次发布避免频繁刷新界面
    func applySelection(_ assets: [PHAsset], select: Bool) {
        guard !assets.isEmpty else { return }
        var order = selectedOrder
        var set = selectedIds
        var changed = false
        for asset in assets {
            guard !isExisting(asset) else { continue }
            let id = asset.localIdentifier
            if select {
                if !set.contains(id) {
                    order.append(id)
                    set.insert(id)
                    changed = true
                }
            } else if set.contains(id) {
                order.removeAll { $0 == id }
                set.remove(id)
                changed = true
            }
        }
        if changed {
            selectedOrder = order
            selectedIds = set
        }
    }

    /// 单元格显示时再按原始文件名做一次兜底匹配（老版本导入的素材没有映射记录）
    func resolveNameIfNeeded(for asset: PHAsset) {
        let id = asset.localIdentifier
        guard !existingIds.contains(id), !nameResolved.contains(id),
              !pendingNameChecks.contains(id), !index.plainNames.isEmpty else { return }
        pendingNameChecks.insert(id)
        let names = index.plainNames
        Task { [weak self] in
            let raw = await MediaImporter.originalFilename(of: asset)
            await MainActor.run {
                guard let self else { return }
                self.pendingNameChecks.remove(id)
                self.nameResolved.insert(id)
                if let raw {
                    let plain = MediaImporter.plainName(raw)
                    if !plain.isEmpty, names.contains(plain),
                       !self.existingIds.contains(id) {
                        self.existingIds.insert(id)
                        self.existingVersion += 1
                        self.selectedOrder.removeAll { $0 == id }
                        self.selectedIds = Set(self.selectedOrder)
                    }
                }
            }
        }
    }

    func thumbnailSize(for width: CGFloat) -> CGSize {
        let cell = max(60, floor((width - 6) / 4))
        let scale = UIScreen.main.scale
        return CGSize(width: cell * scale, height: cell * scale)
    }

    func cachedThumbnail(for asset: PHAsset, size: CGSize) -> UIImage? {
        thumbCache.object(forKey: thumbKey(asset, size))
    }

    private func thumbKey(_ asset: PHAsset, _ size: CGSize) -> NSString {
        "\(asset.localIdentifier)-\(Int(size.width))x\(Int(size.height))" as NSString
    }

    @discardableResult
    func requestThumbnail(for asset: PHAsset, size: CGSize,
                          completion: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        let key = thumbKey(asset, size)
        if let hit = thumbCache.object(forKey: key) {
            completion(hit)
            return PHInvalidImageRequestID
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return imageManager.requestImage(for: asset, targetSize: size,
                                         contentMode: .aspectFill, options: options) { [weak self] image, info in
            let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            DispatchQueue.main.async {
                if let image, !cancelled, !degraded {
                    let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
                    self?.thumbCache.setObject(image, forKey: key, cost: cost)
                }
                completion(image)
            }
        }
    }

    func cancelRequest(_ id: PHImageRequestID) {
        guard id != PHInvalidImageRequestID else { return }
        imageManager.cancelImageRequest(id)
    }

    func startCaching(_ assets: [PHAsset], size: CGSize) {
        imageManager.startCachingImages(for: assets, targetSize: size,
                                        contentMode: .aspectFill, options: nil)
    }

    func stopCaching(_ assets: [PHAsset], size: CGSize) {
        imageManager.stopCachingImages(for: assets, targetSize: size,
                                       contentMode: .aspectFill, options: nil)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started else { return }
            self.fetchAssets()
        }
    }
}

final class PhotoAssetCell: UICollectionViewCell {
    static let reuseId = "PhotoAssetCell"

    let imageView = UIImageView()
    private let dimView = UIView()
    private let checkButton = UIButton(type: .custom)
    private let durationLabel = UILabel()
    private let existingLabel = UILabel()
    private let orderLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let gradient = CAGradientLayer()

    fileprivate(set) var representedId: String = ""
    fileprivate var requestId: PHImageRequestID = PHInvalidImageRequestID
    var onCheck: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor(Theme.chipBg)
        contentView.clipsToBounds = true

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)

        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        dimView.translatesAutoresizingMaskIntoConstraints = false
        dimView.isHidden = true
        contentView.addSubview(dimView)

        gradient.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.45).cgColor]
        gradient.locations = [0.55, 1.0]
        contentView.layer.addSublayer(gradient)

        checkButton.translatesAutoresizingMaskIntoConstraints = false
        checkButton.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        checkButton.layer.borderColor = UIColor.white.cgColor
        checkButton.layer.borderWidth = 1.2
        checkButton.layer.cornerRadius = 11
        checkButton.tintColor = .white
        checkButton.setImage(UIImage(systemName: "checkmark",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)), for: .normal)
        checkButton.addTarget(self, action: #selector(checkTapped), for: .touchUpInside)
        contentView.addSubview(checkButton)

        orderLabel.translatesAutoresizingMaskIntoConstraints = false
        orderLabel.font = .systemFont(ofSize: 10, weight: .bold)
        orderLabel.textColor = .white
        orderLabel.textAlignment = .center
        orderLabel.isHidden = true
        checkButton.addSubview(orderLabel)

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        durationLabel.textColor = .white
        durationLabel.textAlignment = .center
        durationLabel.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        durationLabel.layer.cornerRadius = 4
        durationLabel.clipsToBounds = true
        contentView.addSubview(durationLabel)

        existingLabel.translatesAutoresizingMaskIntoConstraints = false
        existingLabel.text = "已有"
        existingLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        existingLabel.textColor = .white
        existingLabel.textAlignment = .center
        existingLabel.backgroundColor = UIColor.black.withAlphaComponent(0.58)
        existingLabel.layer.cornerRadius = 4
        existingLabel.clipsToBounds = true
        existingLabel.isHidden = true
        contentView.addSubview(existingLabel)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true
        spinner.color = .white
        contentView.addSubview(spinner)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            dimView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            dimView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            dimView.topAnchor.constraint(equalTo: contentView.topAnchor),
            dimView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            checkButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            checkButton.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
            checkButton.widthAnchor.constraint(equalToConstant: 22),
            checkButton.heightAnchor.constraint(equalToConstant: 22),

            orderLabel.leadingAnchor.constraint(equalTo: checkButton.leadingAnchor),
            orderLabel.trailingAnchor.constraint(equalTo: checkButton.trailingAnchor),
            orderLabel.topAnchor.constraint(equalTo: checkButton.topAnchor),
            orderLabel.bottomAnchor.constraint(equalTo: checkButton.bottomAnchor),

            durationLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            durationLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            durationLabel.heightAnchor.constraint(equalToConstant: 17),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 34),

            existingLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            existingLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            existingLabel.heightAnchor.constraint(equalToConstant: 17),
            existingLabel.widthAnchor.constraint(equalToConstant: 34),

            spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradient.frame = contentView.bounds
        checkButton.layer.cornerRadius = 11
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        representedId = ""
        if requestId != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(requestId)
            requestId = PHInvalidImageRequestID
        }
        imageView.image = nil
        orderLabel.isHidden = true
        spinner.stopAnimating()
        onCheck = nil
    }

    @objc private func checkTapped() {
        onCheck?()
    }

    func setState(selected: Bool, existing: Bool, order: Int) {
        dimView.isHidden = !existing
        existingLabel.isHidden = !existing
        checkButton.isUserInteractionEnabled = !existing
        if existing {
            checkButton.backgroundColor = UIColor(Theme.ink2).withAlphaComponent(0.78)
            checkButton.layer.borderColor = UIColor.clear.cgColor
            checkButton.layer.borderWidth = 0
            checkButton.setImage(UIImage(systemName: "checkmark",
                                         withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)), for: .normal)
            orderLabel.isHidden = true
        } else if selected {
            checkButton.backgroundColor = UIColor(Theme.primary)
            checkButton.layer.borderColor = UIColor.white.cgColor
            checkButton.layer.borderWidth = 1.5
            checkButton.setImage(nil, for: .normal)
            orderLabel.text = "\(order)"
            orderLabel.isHidden = false
        } else {
            checkButton.backgroundColor = UIColor.black.withAlphaComponent(0.22)
            checkButton.layer.borderColor = UIColor.white.cgColor
            checkButton.layer.borderWidth = 1.2
            checkButton.setImage(UIImage(systemName: "checkmark",
                                         withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)), for: .normal)
            checkButton.tintColor = .clear
            orderLabel.isHidden = true
        }
        if !existing, selected {
            checkButton.tintColor = .white
        } else if !existing {
            checkButton.tintColor = .clear
        }
    }

    func configureDuration(_ asset: PHAsset) {
        if asset.mediaType == .video {
            let total = max(0, Int(asset.duration.rounded()))
            let m = total / 60
            let s = total % 60
            durationLabel.text = " \(m):\(String(format: "%02d", s)) "
            durationLabel.isHidden = false
        } else {
            durationLabel.isHidden = true
        }
    }

    func showLoading() {
        spinner.startAnimating()
    }

    func stopLoading() {
        spinner.stopAnimating()
    }
}

struct PhotoPickerView: UIViewRepresentable {
    @ObservedObject var model: PhotoPickerModel
    let onPreview: (PHAsset) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        layout.sectionInset = .zero
        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = UIColor(Theme.bg)
        cv.alwaysBounceVertical = true
        cv.contentInsetAdjustmentBehavior = .never
        cv.showsVerticalScrollIndicator = false
        cv.register(PhotoAssetCell.self, forCellWithReuseIdentifier: PhotoAssetCell.reuseId)
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        cv.prefetchDataSource = context.coordinator
        context.coordinator.collectionView = cv

        let longPress = UILongPressGestureRecognizer(target: context.coordinator,
                                                     action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.28
        longPress.delegate = context.coordinator
        cv.addGestureRecognizer(longPress)
        context.coordinator.longPress = longPress

        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleSelectPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        cv.addGestureRecognizer(pan)
        context.coordinator.selectPan = pan
        return cv
    }

    func updateUIView(_ uiView: UICollectionView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync()
    }

    static func dismantleUIView(_ uiView: UICollectionView, coordinator: Coordinator) {
        coordinator.cleanup()
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UICollectionViewDataSourcePrefetching, UIGestureRecognizerDelegate {
        var parent: PhotoPickerView
        weak var collectionView: UICollectionView?
        var longPress: UILongPressGestureRecognizer?
        var selectPan: UIPanGestureRecognizer?

        private var lastAssetsVersion = -1
        private var lastExistingVersion = -1
        private var lastSelection = Set<String>()
        private var lastSelectedOrder: [String] = []

        private var dragging = false
        private var dragSelect = true
        /// 拖选起点 / 终点在网格中的线性编号（0 起，从左到右、从上到下）
        private var dragStartIndex: Int?
        private var dragCurrentIndex: Int?
        /// 拖选开始前的勾选快照：范围变化时以此为基础重算，移出范围的格子恢复原状
        private var dragBaseOrder: [String] = []
        private var dragBaseIds: Set<String> = []
        /// 上一次手指位置（窗口坐标，与滚动无关），用于自动滚动/更新终点
        private var lastPaintWindowPoint: CGPoint?
        /// 拖到上下边缘时自动滚动
        private var dragTimer: Timer?
        private let columnCount = 4
        private let gridGap: CGFloat = 2

        init(_ parent: PhotoPickerView) {
            self.parent = parent
        }

        deinit {
            dragTimer?.invalidate()
        }

        func cleanup() {
            stopDragTimer()
            dragging = false
            dragStartIndex = nil
            dragCurrentIndex = nil
            dragBaseOrder = []
            dragBaseIds = []
            lastPaintWindowPoint = nil
            collectionView?.isScrollEnabled = true
        }

        func sync() {
            guard let cv = collectionView else { return }
            if lastAssetsVersion != parent.model.assets.count {
                lastAssetsVersion = parent.model.assets.count
                cv.reloadData()
                lastExistingVersion = parent.model.existingVersion
                lastSelection = parent.model.selectedIds
                lastSelectedOrder = parent.model.selectedOrder
                return
            }
            if lastExistingVersion != parent.model.existingVersion {
                lastExistingVersion = parent.model.existingVersion
                cv.reloadData()
                lastSelection = parent.model.selectedIds
                lastSelectedOrder = parent.model.selectedOrder
                return
            }
            if lastSelection != parent.model.selectedIds || lastSelectedOrder != parent.model.selectedOrder {
                lastSelection = parent.model.selectedIds
                lastSelectedOrder = parent.model.selectedOrder
                refreshVisible()
            }
        }

        private func refreshVisible() {
            guard let cv = collectionView else { return }
            for indexPath in cv.indexPathsForVisibleItems {
                guard let cell = cv.cellForItem(at: indexPath) as? PhotoAssetCell else { continue }
                if let asset = asset(at: indexPath) {
                    let order = (parent.model.selectedOrder.firstIndex(of: asset.localIdentifier) ?? -1) + 1
                    cell.setState(selected: parent.model.isSelected(asset),
                                  existing: parent.model.isExisting(asset),
                                  order: max(order, 1))
                }
            }
        }

        private func asset(at indexPath: IndexPath) -> PHAsset? {
            guard indexPath.item >= 0, indexPath.item < parent.model.assets.count else { return nil }
            return parent.model.assets[indexPath.item]
        }

        // MARK: DataSource

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.model.assets.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: PhotoAssetCell.reuseId, for: indexPath) as! PhotoAssetCell
            guard let asset = asset(at: indexPath) else { return cell }
            let model = parent.model
            let id = asset.localIdentifier
            cell.representedId = id
            let order = (model.selectedOrder.firstIndex(of: id) ?? -1) + 1
            cell.setState(selected: model.isSelected(asset),
                          existing: model.isExisting(asset),
                          order: max(order, 1))
            cell.configureDuration(asset)
            cell.onCheck = { [weak self, weak cell] in
                guard let self else { return }
                if let cell {
                    let next = !self.parent.model.isSelected(asset)
                    self.parent.model.setSelected(asset, next)
                    let order = (self.parent.model.selectedOrder.firstIndex(of: id) ?? -1) + 1
                    cell.setState(selected: self.parent.model.isSelected(asset),
                                  existing: self.parent.model.isExisting(asset),
                                  order: max(order, 1))
                }
            }

            let size = model.thumbnailSize(for: collectionView.bounds.width > 1 ? collectionView.bounds.width : UIScreen.main.bounds.width)
            if let cached = model.cachedThumbnail(for: asset, size: size) {
                cell.imageView.image = cached
            } else {
                cell.imageView.image = nil
                cell.showLoading()
                cell.requestId = model.requestThumbnail(for: asset, size: size) { [weak cell] image in
                    guard let cell, cell.representedId == id else { return }
                    cell.stopLoading()
                    if let image { cell.imageView.image = image }
                }
            }
            model.resolveNameIfNeeded(for: asset)
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard let asset = asset(at: indexPath) else { return }
            parent.onPreview(asset)
        }

        func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> CGSize {
            let width = collectionView.bounds.width
            let item = max(40, floor((width - 6) / 4))
            return CGSize(width: item, height: item)
        }

        // MARK: Prefetch

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            let assets = indexPaths.compactMap { asset(at: $0) }
            guard !assets.isEmpty else { return }
            let size = parent.model.thumbnailSize(for: collectionView.bounds.width)
            parent.model.startCaching(Array(assets.prefix(24)), size: size)
            for a in assets { parent.model.resolveNameIfNeeded(for: a) }
        }

        func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            let assets = indexPaths.compactMap { asset(at: $0) }
            let size = parent.model.thumbnailSize(for: collectionView.bounds.width)
            parent.model.stopCaching(assets, size: size)
        }

        // MARK: Gestures

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let cv = collectionView else { return false }
            if gestureRecognizer === selectPan,
               let pan = gestureRecognizer as? UIPanGestureRecognizer {
                let v = pan.velocity(in: cv)
                let p = pan.location(in: cv)
                guard let ip = cv.indexPathForItem(at: p),
                      let a = asset(at: ip), !parent.model.isExisting(a) else { return false }
                // 横向滑动直接进入滑动选择；纵向留给列表滚动（长按后再拖可任意方向涂选）
                return abs(v.x) > abs(v.y) * 0.85 && abs(v.x) > 6
            }
            if gestureRecognizer === longPress {
                let p = gestureRecognizer.location(in: cv)
                guard let ip = cv.indexPathForItem(at: p),
                      let a = asset(at: ip), !parent.model.isExisting(a) else { return false }
                return true
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        @objc func handleLongPress(_ g: UILongPressGestureRecognizer) {
            guard let cv = collectionView else { return }
            switch g.state {
            case .began:
                beginDrag(at: g.location(in: nil), collectionView: cv)
            case .changed:
                guard dragging else { return }
                continueDrag(to: g.location(in: nil), collectionView: cv)
            case .ended, .cancelled, .failed:
                endDrag(collectionView: cv)
            default:
                break
            }
        }

        @objc func handleSelectPan(_ g: UIPanGestureRecognizer) {
            guard let cv = collectionView else { return }
            switch g.state {
            case .began:
                beginDrag(at: g.location(in: nil), collectionView: cv)
            case .changed:
                guard dragging else { return }
                continueDrag(to: g.location(in: nil), collectionView: cv)
            case .ended, .cancelled, .failed:
                endDrag(collectionView: cv)
            default:
                break
            }
        }

        /// `windowPoint` 是窗口坐标：自动滚动时内容坐标会变，窗口坐标里手指不动。
        private func beginDrag(at windowPoint: CGPoint, collectionView cv: UICollectionView) {
            let contentPoint = cv.convert(windowPoint, from: nil)
            guard let ip = cv.indexPathForItem(at: contentPoint), let asset = asset(at: ip) else { return }
            let model = parent.model
            guard !model.isExisting(asset) else { return }
            dragging = true
            dragSelect = !model.isSelected(asset)
            dragStartIndex = ip.item
            dragCurrentIndex = ip.item
            dragBaseOrder = model.selectedOrder
            dragBaseIds = model.selectedIds
            lastPaintWindowPoint = windowPoint
            cv.isScrollEnabled = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            applyDragRange(in: cv)
            startDragTimer(cv)
        }

        private func continueDrag(to windowPoint: CGPoint, collectionView cv: UICollectionView) {
            guard dragging else { return }
            lastPaintWindowPoint = windowPoint
            updateDragEndpoint(at: windowPoint, in: cv)
        }

        private func endDrag(collectionView cv: UICollectionView) {
            guard dragging else { return }
            dragging = false
            stopDragTimer()
            dragStartIndex = nil
            dragCurrentIndex = nil
            dragBaseOrder = []
            dragBaseIds = []
            lastPaintWindowPoint = nil
            cv.isScrollEnabled = true
            refreshVisible()
        }

        /// 手指所在位置对应的线性编号：命中格子就用格子编号，
        /// 落在格子间隙/边缘时按 4 列网格几何位置折算，保证快速滑动不漏项。
        private func lineIndex(at windowPoint: CGPoint, in cv: UICollectionView) -> Int? {
            let count = parent.model.assets.count
            guard count > 0, cv.bounds.width > 1 else { return nil }
            let contentPoint = cv.convert(windowPoint, from: nil)
            if let ip = cv.indexPathForItem(at: contentPoint), ip.item < count {
                return ip.item
            }
            let width = cv.bounds.width
            let side = max(40, floor((width - CGFloat(columnCount - 1) * gridGap) / CGFloat(columnCount)))
            let pitch = side + gridGap
            let col = min(max(Int(floor(contentPoint.x / pitch)), 0), columnCount - 1)
            let row = max(0, Int(floor(contentPoint.y / pitch)))
            return min(row * columnCount + col, count - 1)
        }

        private func updateDragEndpoint(at windowPoint: CGPoint, in cv: UICollectionView) {
            guard dragging, let start = dragStartIndex,
                  let idx = lineIndex(at: windowPoint, in: cv) else { return }
            guard idx != dragCurrentIndex else { return }
            dragCurrentIndex = idx
            applyDragRange(in: cv)
        }

        private func applyDragRange(in cv: UICollectionView) {
            guard dragging, let start = dragStartIndex, let end = dragCurrentIndex else { return }
            let range = min(start, end)...max(start, end)
            parent.model.applyDragRange(baseOrder: dragBaseOrder, baseIds: dragBaseIds,
                                        range: range, select: dragSelect)
            refreshVisible()
        }

        // MARK: 拖到边缘自动滚动

        private func startDragTimer(_ cv: UICollectionView) {
            stopDragTimer()
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self, weak cv] _ in
                Task { @MainActor in
                    guard let self, let cv, self.dragging else { return }
                    self.dragTick(cv)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            dragTimer = timer
        }

        private func stopDragTimer() {
            dragTimer?.invalidate()
            dragTimer = nil
        }

        private func dragTick(_ cv: UICollectionView) {
            guard let wp = lastPaintWindowPoint else { return }
            let visible = cv.convert(cv.bounds, to: nil)
            let edge: CGFloat = 64
            let bottomGap = visible.maxY - wp.y
            let topGap = wp.y - visible.minY
            var delta: CGFloat = 0
            if bottomGap >= 0, bottomGap <= edge {
                delta = min(16, max(3, (edge - bottomGap) / 4))
            } else if topGap >= 0, topGap <= edge {
                delta = -min(16, max(3, (edge - topGap) / 4))
            }
            guard delta != 0 else { return }
            let minY = -cv.adjustedContentInset.top
            let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            let current = cv.contentOffset.y
            let next = min(maxY, max(minY, current + delta))
            guard abs(next - current) > 0.01 else { return }
            cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: next)
            // 内容滚过手指下方时，按当前位置重算终点，范围随之延伸
            updateDragEndpoint(at: wp, in: cv)
        }
    }
}

/// 点开素材大图/视频预览，并可在这里勾选或取消勾选
struct PhotoAssetPreview: View {
    let asset: PHAsset
    @ObservedObject var model: PhotoPickerModel
    let onClose: () -> Void

    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var loading = true
    @State private var failed = false
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.opacity(max(0.25, 1 - Double(dragOffset) / 420)).ignoresSafeArea()

            if asset.mediaType == .video {
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else if failed {
                    Text("视频加载失败")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.75))
                } else {
                    ProgressView().tint(.white).scaleEffect(1.2)
                }
            } else {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if failed {
                    Text("照片加载失败")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.75))
                } else {
                    ProgressView().tint(.white).scaleEffect(1.2)
                }
            }

            VStack {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                Spacer()

                HStack {
                    Spacer()
                    let existing = model.isExisting(asset)
                    Button {
                        model.toggle(asset)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: existing ? "checkmark.circle.fill"
                                  : (model.isSelected(asset) ? "checkmark.circle.fill" : "circle"))
                                .font(.system(size: 17))
                            Text(existing ? "已有，不可重复导入"
                                 : (model.isSelected(asset) ? "已选择，点击取消" : "选择"))
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 42)
                        .background(existing ? Color.white.opacity(0.18)
                                    : (model.isSelected(asset) ? Theme.primary : Color.black.opacity(0.55)))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(existing)
                    Spacer()
                }
                .padding(.bottom, 26)
            }
            .offset(y: dragOffset)
        }
        // 预览里向下滑只退出预览、回到选择列表，不要把整个导入面板也带下去
        .simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .onChanged { value in
                    let dy = value.translation.height
                    guard dy > 0, abs(dy) > abs(value.translation.width) else { return }
                    dragOffset = dy
                }
                .onEnded { value in
                    let dy = value.translation.height
                    if dy > 90, abs(dy) > abs(value.translation.width) {
                        onClose()
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            dragOffset = 0
                        }
                    }
                }
        )
        .onAppear { load() }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func load() {
        loading = true
        failed = false
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { av, _, _ in
                DispatchQueue.main.async {
                    self.loading = false
                    if let av {
                        let p = AVPlayer(playerItem: AVPlayerItem(asset: av))
                        self.player = p
                        p.play()
                    } else {
                        self.failed = true
                    }
                }
            }
        } else {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .exact
            let target = CGSize(width: 2048, height: 2048)
            PHImageManager.default().requestImage(for: asset, targetSize: target,
                                                 contentMode: .aspectFit, options: options) { img, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if degraded { return }
                DispatchQueue.main.async {
                    self.loading = false
                    if let img {
                        self.image = img
                    } else {
                        self.failed = true
                    }
                }
            }
        }
    }
}
