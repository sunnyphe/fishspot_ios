import AVFoundation
import AVKit
import CoreLocation
import CoreMedia
import ImageIO
import Photos
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import HXPhotoPicker

// MARK: - 拍摄结果

struct CameraCapture: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let isVideo: Bool
    let shotAt: Date
}

/// 给拍摄文件补充 GPS 元数据：
/// 会员上传时服务端仍从 EXIF / 视频元数据读坐标，补进去后相机素材与相册导入完全同口径。
enum CameraFileUtil {
    static func embedLocationInPhoto(url: URL, lat: Double, lng: Double) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        var props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        var gps = (props[kCGImagePropertyGPSDictionary] as? [CFString: Any]) ?? [:]
        gps[kCGImagePropertyGPSLatitude] = abs(lat)
        gps[kCGImagePropertyGPSLatitudeRef] = lat >= 0 ? "N" : "S"
        gps[kCGImagePropertyGPSLongitude] = abs(lng)
        gps[kCGImagePropertyGPSLongitudeRef] = lng >= 0 ? "E" : "W"
        props[kCGImagePropertyGPSDictionary] = gps
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-camera-final-\(UUID().uuidString).jpg")
        guard let dest = CGImageDestinationCreateWithURL(dst as CFURL,
                                                         UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: dst)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: dst)
            return true
        } catch {
            try? FileManager.default.removeItem(at: dst)
            return false
        }
    }

    static func embedLocationInVideo(source: URL, lat: Double, lng: Double) async -> URL? {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough) else {
            return nil
        }
        let iso = String(format: "%+.6f%+.6f/", lat, lng)
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier.quickTimeMetadataLocationISO6709
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = iso as NSString

        var metadata: [AVMetadataItem] = []
        if let existing = try? await asset.load(.metadata) {
            for m in existing where m.identifier != AVMetadataIdentifier.quickTimeMetadataLocationISO6709 {
                metadata.append(m)
            }
        }
        metadata.append(item)

        let ext = source.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-camera-final-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dst)
        session.metadata = metadata
        session.outputURL = dst
        session.outputFileType = ext == "mov" ? .mov : .mp4
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { cont.resume() }
        }
        guard session.status == .completed, FileManager.default.fileExists(atPath: dst.path) else {
            try? FileManager.default.removeItem(at: dst)
            return nil
        }
        do {
            if FileManager.default.fileExists(atPath: source.path) {
                _ = try FileManager.default.replaceItemAt(source, withItemAt: dst)
            } else {
                try FileManager.default.moveItem(at: dst, to: source)
            }
            return source
        } catch {
            return dst
        }
    }
}

// MARK: - 拍照流程

/// 拍照入口：相机界面、拍照/录像预览（含重拍/完成）由 HXPhotoPicker 提供，
/// 拍完后进入现有的「拍照添加」页补名称、备注、定位并入库。
@MainActor
struct CameraFlowView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var capture: CameraCapture?
    @State private var launched = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let capture {
                PhotoAddPage(capture: capture)
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .onAppear {
            Task { await launchCamera() }
        }
    }

    private func launchCamera() async {
        guard !launched else { return }
        launched = true
        // 等 fullScreenCover 完成转场，再在上面弹出系统相机控制器
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled, let vc = topViewController() else {
            dismiss()
            return
        }

        var config = CameraConfiguration()
        config.languageType = .simplifiedChinese
        config.modalPresentationStyle = .fullScreen
        config.tintColor = UIColor(Theme.primary)
        config.takePhotoMode = .press
        config.videoMaximumDuration = 60
        config.videoMinimumDuration = 1
        config.isSaveSystemAlbum = false
        config.allowsEditing = false
        config.sessionPreset = .hd1920x1080
        config.aspectRatio = ._9x16
        config.position = .back
        config.shouldAutorotate = false
        config.supportedInterfaceOrientations = .portrait

        do {
            let picked = try await HX.capture(config, type: .all, fromVC: vc)
            guard let made = makeCapture(picked.result) else {
                dismiss()
                return
            }
            capture = made
        } catch {
            // 用户取消或相机不可用：退出整个拍照流程
            dismiss()
        }
    }

    private func makeCapture(_ result: CameraController.Result) -> CameraCapture? {
        switch result {
        case .image(let image):
            guard let data = image.jpegData(compressionQuality: 0.95) else { return nil }
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("fs-camera-\(UUID().uuidString).jpg")
            do {
                try data.write(to: dst, options: .atomic)
            } catch {
                return nil
            }
            return CameraCapture(id: UUID(), url: dst, isVideo: false, shotAt: Date())
        case .video(let src):
            let ext = src.pathExtension.isEmpty ? "mp4" : src.pathExtension.lowercased()
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("fs-camera-\(UUID().uuidString).\(ext)")
            do {
                try? FileManager.default.removeItem(at: dst)
                try FileManager.default.copyItem(at: src, to: dst)
                try? FileManager.default.removeItem(at: src)
            } catch {
                return nil
            }
            return CameraCapture(id: UUID(), url: dst, isVideo: true, shotAt: Date())
        }
    }

    private func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}

@MainActor
private struct PhotoAddPage: View {
    let capture: CameraCapture
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var locator = UserLocation.shared
    @ObservedObject private var mgr = UploadManager.shared

    @State private var name = ""
    @State private var note = ""
    @State private var place = ""
    @State private var lat: Double?
    @State private var lng: Double?
    @State private var locating = true
    @State private var saving = false
    @State private var showLocationAlert = false
    @State private var player: AVPlayer?
    @State private var image: UIImage?
    @State private var geoResolved = false

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Text("拍照添加")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                Spacer()
            }
            .frame(height: 52)
            .background(Color.black.ignoresSafeArea(edges: .top))

            ScrollView {
                VStack(spacing: 14) {
                    mediaCard
                    infoCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
            .background(Theme.bg.ignoresSafeArea())

            bottomBar
        }
        .background(Theme.bg.ignoresSafeArea())
        .onAppear {
            if capture.isVideo {
                player = AVPlayer(url: capture.url)
            } else if let img = UIImage(contentsOfFile: capture.url.path) {
                image = img
            }
            if let c = locator.coordinate {
                useLocation(c)
            } else {
                locator.request()
            }
        }
        .onChange(of: locator.fixToken) { _ in
            if let c = locator.coordinate {
                useLocation(c)
            }
        }
        .alert("定位没打开", isPresented: $showLocationAlert) {
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("拍照添加需要当前位置来生成钓点，请在系统设置中允许小包钓点使用定位。")
        }
    }

    private var mediaCard: some View {
        ZStack {
            Color.black
            if capture.isVideo {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView().tint(.white)
                }
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .frame(height: 220)
        .frame(maxWidth: .infinity)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            Button {
                if locator.denied {
                    showLocationAlert = true
                } else if lat == nil {
                    locating = true
                    locator.request()
                }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 15))
                        .foregroundColor(Theme.primary)
                        .frame(width: 22)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("位置")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.ink2)
                        Text(locationText)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(Theme.ink)
                            .multilineTextAlignment(.leading)
                        if let lat, let lng {
                            Text(String(format: "%.5f, %.5f", lat, lng))
                                .font(.system(size: 11.5))
                                .foregroundColor(Theme.ink2)
                        }
                    }

                    Spacer(minLength: 0)

                    if lat == nil && locating {
                        ProgressView().scaleEffect(0.75)
                    } else if lat == nil {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13))
                            .foregroundColor(Theme.primaryDark)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            divider

            HStack(spacing: 10) {
                Text("名称")
                    .font(.system(size: 13.5))
                    .foregroundColor(Theme.ink2)
                    .frame(width: 38, alignment: .leading)
                TextField("钓点名称", text: $name)
                    .font(.system(size: 14.5))
                    .foregroundColor(Theme.ink)
                    .disableAutocorrection(true)
            }
            .padding(.horizontal, 14)
            .frame(height: 52)

            divider

            HStack(alignment: .top, spacing: 10) {
                Text("备注")
                    .font(.system(size: 13.5))
                    .foregroundColor(Theme.ink2)
                    .frame(width: 38, alignment: .leading)
                    .padding(.top, 2)
                TextField("添加备注（选填）", text: $note, axis: .vertical)
                    .font(.system(size: 14.5))
                    .foregroundColor(Theme.ink)
                    .lineLimit(2...4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var divider: some View {
        Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 46)
    }

    private var locationText: String {
        if let lat, let lng {
            if !place.isEmpty { return place }
            return String(format: "%.5f, %.5f", lat, lng)
        }
        if locator.denied { return "未获取到定位，点击重试" }
        return locating ? "正在获取定位…" : "未获取到定位，点击重试"
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                try? FileManager.default.removeItem(at: capture.url)
                dismiss()
            } label: {
                Text("放弃添加")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.ink2)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Theme.line, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(saving)

            Button {
                Task { await save() }
            } label: {
                HStack(spacing: 6) {
                    if saving { ProgressView().tint(.white).scaleEffect(0.8) }
                    Text("确定")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(lat != nil && !saving ? Theme.primary : Theme.primary.opacity(0.45))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(lat == nil || saving)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(Color.white.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.line).frame(height: 0.7)
        }
    }

    private func useLocation(_ coordinate: CLLocationCoordinate2D) {
        guard lat == nil else { return }
        // CLLocationManager 返回的就是 WGS-84，原样作为业务坐标存储；
        // 显示到地图时由地图层统一转 GCJ-02。
        lat = coordinate.latitude
        lng = coordinate.longitude
        locating = false
        Task {
            await resolvePlace(lat: coordinate.latitude, lng: coordinate.longitude)
        }
    }

    private func resolvePlace(lat: Double, lng: Double) async {
        guard !geoResolved else { return }
        geoResolved = true
        // 这里只补位置地址展示；钓点名称等本地生成后再由服务端算法查询改名
        let info = await PlaceResolver.fetch(lat: lat, lng: lng)
        await MainActor.run {
            if let info, !info.place.isEmpty {
                place = info.place
            } else if place.isEmpty {
                place = String(format: "%.4f, %.4f", lat, lng)
            }
        }
    }

    private func save() async {
        guard !saving, let la = lat, let ln = lng else { return }
        saving = true
        defer { saving = false }

        var url = capture.url
        var embedded = false
        if capture.isVideo {
            if let out = await CameraFileUtil.embedLocationInVideo(source: capture.url, lat: la, lng: ln) {
                url = out
                embedded = true
            }
        } else {
            embedded = CameraFileUtil.embedLocationInPhoto(url: capture.url, lat: la, lng: ln)
        }

        let rawName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPlace = place.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        // 用户没手改名称时，本地先用日期临时名建点，再异步查服务端算法改名；
        // 查询期间钓点名称右下角显示「查询钓点……」。
        let userNamed = !rawName.isEmpty
        let baseName = userNamed ? rawName : SpotRules.fallbackName(capture.shotAt)
        let alive = app.spots.map { $0.name }
        let unique = SpotRules.uniqueName(baseName, existing: alive)
        let spotUuid = SyncService.shared.localCreateSpot(name: unique, lat: la, lng: ln,
                                                          place: finalPlace, note: finalNote)
        if !userNamed {
            SyncService.shared.startSpotNameLookup(uuid: spotUuid, lat: la, lng: ln)
        }

        let pathExt = capture.url.pathExtension.lowercased()
        let ext = pathExt.isEmpty ? (capture.isVideo ? "mp4" : "jpg") : pathExt
        let mime: String
        if capture.isVideo {
            mime = ext == "mov" ? "video/quicktime" : "video/mp4"
        } else {
            mime = "image/jpeg"
        }
        let stamp = Self.stampFormatter.string(from: capture.shotAt)
        let displayName = "拍照_\(stamp).\(ext)"
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        var pick = PickedMedia(url: url, ext: ext, mime: mime,
                               isVideo: capture.isVideo, size: size,
                               displayName: displayName, spotUuid: spotUuid,
                               shotAt: capture.shotAt, noGps: !embedded)
        pick.mediaUuid = MediaImporter.newMediaUuid()
        pick.lat = la
        pick.lng = ln

        mgr.enqueue([pick], species: "", note: finalNote)
        if url != capture.url {
            try? FileManager.default.removeItem(at: capture.url)
        }
        app.applySyncResult()
        if let spot = app.spots.first(where: { $0.uuid == spotUuid }) {
            app.markFreshSpot(spot.key)
        }
        if userNamed {
            app.showToast(SyncService.shared.canBackupToCloud ? "已添加钓点「\(unique)」" : "已保存到本机")
        } else {
            app.showToast(SyncService.shared.canBackupToCloud ? "已添加钓点，正在查询钓点名称…" : "已保存到本机，正在查询钓点名称…")
        }
        dismiss()
    }
}
