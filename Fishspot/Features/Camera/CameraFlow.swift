import AVFoundation
import AVKit
import CoreLocation
import CoreMedia
import ImageIO
import Photos
import SwiftUI
import UniformTypeIdentifiers
import UIKit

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
        if props[kCGImagePropertyOrientation] == nil {
            props[kCGImagePropertyOrientation] = 6
        }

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

        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-camera-final-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: dst)
        session.metadata = metadata
        session.outputURL = dst
        session.outputFileType = .mov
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

// MARK: - 相机控制器

final class CameraController: NSObject, ObservableObject {
    @Published private(set) var isAuthorized = false
    @Published private(set) var denied = false
    @Published private(set) var configured = false
    @Published private(set) var position: AVCaptureDevice.Position = .back
    @Published var flashOn = false
    @Published private(set) var flashAvailable = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordingSeconds = 0
    /// 录像时没有麦克风权限的提示文字（开始录像时展示）
    @Published private(set) var recordingNotice: String?
    @Published private(set) var capturing = false
    @Published var errorMessage: String?
    @Published private(set) var micAvailable = false
    @Published private(set) var lastCapture: CameraCapture?

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.pheapp.fishspot.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var configuredInternal = false
    private var starting = false
    private var photoDelegate: PhotoCaptureProcessor?
    private var recordingURL: URL?
    private var recordStartedAt: Date?
    private var timer: Timer?
    private var discardRecording = false

    func start() {
        if configuredInternal {
            sessionQueue.async {
                // 用户可能刚在系统设置里打开了麦克风权限，回到相机页时补加音频输入
                if self.audioInput == nil,
                   AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                   let device = AVCaptureDevice.default(for: .audio),
                   let input = try? AVCaptureDeviceInput(device: device) {
                    self.session.beginConfiguration()
                    if self.session.canAddInput(input) {
                        self.session.addInput(input)
                        self.audioInput = input
                    }
                    self.session.commitConfiguration()
                }
                if !self.session.isRunning { self.session.startRunning() }
                if self.flashOn { self.applyTorch(true) }
                let hasAudio = self.audioInput != nil
                DispatchQueue.main.async {
                    self.micAvailable = hasAudio
                    if self.isAuthorized == false {
                        self.isAuthorized = true
                        self.denied = false
                    }
                }
            }
            return
        }
        guard !starting else { return }
        starting = true
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            requestMicThenConfigure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.requestMicThenConfigure()
                    } else {
                        self.starting = false
                        self.isAuthorized = false
                        self.denied = true
                    }
                }
            }
        default:
            starting = false
            DispatchQueue.main.async {
                self.isAuthorized = false
                self.denied = true
            }
        }
    }

    private func requestMicThenConfigure() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.configureSession()
            }
        } else {
            configureSession()
        }
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.configuredInternal {
                if !self.session.isRunning { self.session.startRunning() }
                return
            }
            let desired = self.position
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.high) {
                self.session.sessionPreset = .high
            }
            if let input = self.makeVideoInput(position: desired) {
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.videoInput = input
                }
            }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               self.audioInput == nil,
               let device = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.audioInput = input
            }
            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }
            if self.session.canAddOutput(self.movieOutput) {
                self.session.addOutput(self.movieOutput)
            }
            self.session.commitConfiguration()
            self.configureConnections(position: desired)
            if self.session.isRunning == false {
                self.session.startRunning()
            }
            self.configuredInternal = true
            let hasFlash = self.videoInput?.device.hasFlash ?? false
            let hasAudio = self.audioInput != nil
            if self.flashOn { self.applyTorch(true) }
            DispatchQueue.main.async {
                self.configured = true
                self.starting = false
                self.isAuthorized = true
                self.denied = false
                self.flashAvailable = hasFlash
                self.micAvailable = hasAudio
            }
        }
    }

    private func makeVideoInput(position: AVCaptureDevice.Position) -> AVCaptureDeviceInput? {
        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
            ?? AVCaptureDevice.default(for: .video)
        guard let device, let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        return input
    }

    private func configureConnections(position: AVCaptureDevice.Position) {
        if let conn = photoOutput.connection(with: .video) {
            if conn.isVideoOrientationSupported { conn.videoOrientation = .portrait }
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = position == .front
            }
        }
        if let conn = movieOutput.connection(with: .video) {
            if conn.isVideoOrientationSupported { conn.videoOrientation = .portrait }
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = position == .front
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyTorch(false)
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func flipCamera() {
        guard !isRecording, !capturing else { return }
        let next: AVCaptureDevice.Position = (position == .back) ? .front : .back
        position = next
        sessionQueue.async { [weak self] in
            guard let self, let old = self.videoInput else { return }
            self.session.beginConfiguration()
            self.session.removeInput(old)
            if let input = self.makeVideoInput(position: next), self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
            } else if self.session.canAddInput(old) {
                self.session.addInput(old)
            }
            self.session.commitConfiguration()
            self.configureConnections(position: next)
            if self.flashOn { self.applyTorch(true) }
            let hasFlash = self.videoInput?.device.hasFlash ?? false
            DispatchQueue.main.async {
                self.flashAvailable = hasFlash
            }
        }
    }

    func toggleFlash() {
        flashOn.toggle()
        let on = flashOn
        sessionQueue.async { [weak self] in
            self?.applyTorch(on)
        }
    }

    private func applyTorch(_ on: Bool) {
        guard let device = videoInput?.device, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            if on, device.isTorchModeSupported(.on) {
                try device.setTorchModeOn(level: min(0.8, AVCaptureDevice.maxAvailableTorchLevel))
            } else {
                device.torchMode = .off
            }
            device.unlockForConfiguration()
        } catch {
            // 某些机型前置无闪光灯，忽略即可
        }
    }

    func capturePhoto() {
        guard isAuthorized, !isRecording, !capturing else { return }
        capturing = true
        errorMessage = nil
        let useFlash = flashOn && (videoInput?.device.hasFlash ?? false)
        let processor = PhotoCaptureProcessor { [weak self] data in
            DispatchQueue.main.async {
                guard let self else { return }
                self.capturing = false
                self.photoDelegate = nil
                guard let data, !data.isEmpty else {
                    self.errorMessage = "拍照失败，请重试"
                    return
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("fs-camera-\(UUID().uuidString).jpg")
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    self.errorMessage = "照片保存失败"
                    return
                }
                self.lastCapture = CameraCapture(id: UUID(), url: url, isVideo: false, shotAt: Date())
            }
        }
        photoDelegate = processor
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureConnections(position: self.position)
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.jpeg) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            } else {
                settings = AVCapturePhotoSettings()
            }
            if self.videoInput?.device.hasFlash == true {
                settings.flashMode = useFlash ? .on : .off
            } else {
                settings.flashMode = .off
            }
            self.photoOutput.capturePhoto(with: settings, delegate: processor)
        }
    }

    func startRecording() {
        guard isAuthorized, !isRecording, !capturing else { return }
        errorMessage = nil
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized || !micAvailable {
            recordingNotice = "未开启麦克风权限，录像将没有声音"
        } else {
            recordingNotice = nil
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-camera-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)
        recordingURL = url
        recordStartedAt = Date()
        discardRecording = false
        isRecording = true
        recordingSeconds = 0
        if flashOn { applyTorch(true) }
        startTimer()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureConnections(position: self.position)
            if !self.movieOutput.isRecording {
                self.movieOutput.startRecording(to: url, recordingDelegate: self)
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        recordingNotice = nil
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            } else {
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.stopTimer()
                }
            }
        }
    }

    func resetCapture() {
        lastCapture = nil
        errorMessage = nil
        recordingNotice = nil
    }

    /// 用户点左上角退出：若正在录像，安静丢弃这次结果
    func abort() {
        discardRecording = true
        recordingNotice = nil
        if isRecording {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            }
        }
        stop()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let start = self.recordStartedAt else { return }
                self.recordingSeconds = max(0, Int(Date().timeIntervalSince(start).rounded()))
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        recordStartedAt = nil
    }

    private func handleFinishedVideo(url: URL, error: Error?) {
        let started = recordStartedAt ?? Date()
        stopTimer()
        isRecording = false
        recordingNotice = nil
        if discardRecording {
            discardRecording = false
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
            return
        }
        let ns = error as NSError?
        let success = error == nil || (ns?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        guard success else {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
            errorMessage = error?.localizedDescription ?? "录像失败，请重试"
            return
        }
        recordingURL = nil
        lastCapture = CameraCapture(id: UUID(), url: url, isVideo: true, shotAt: started)
    }
}

extension CameraController: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        DispatchQueue.main.async { [weak self] in
            self?.handleFinishedVideo(url: outputFileURL, error: error)
        }
    }
}

private final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Data?) -> Void
    private var finished = false

    init(completion: @escaping (Data?) -> Void) {
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        guard !finished else { return }
        finished = true
        if error != nil {
            completion(nil)
        } else {
            completion(photo.fileDataRepresentation())
        }
    }
}

// MARK: - 预览层

final class CameraPreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let position: AVCaptureDevice.Position

    func makeUIView(context: Context) -> CameraPreviewUIView {
        let view = CameraPreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        configure(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: CameraPreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        configure(uiView.previewLayer)
    }

    private func configure(_ layer: AVCaptureVideoPreviewLayer) {
        guard let conn = layer.connection else { return }
        if conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = position == .front
        }
    }
}

// MARK: - 拍照流程

@MainActor
struct CameraFlowView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = CameraController()
    @ObservedObject private var locator = UserLocation.shared

    private enum Stage { case camera, preview, photoAdd }
    @State private var stage: Stage = .camera
    @State private var captured: CameraCapture?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch stage {
            case .camera:
                CameraStageView(controller: controller, onExit: {
                    controller.abort()
                    dismiss()
                })
            case .preview:
                if let c = captured {
                    CameraPreviewStage(capture: c, onCancel: {
                        try? FileManager.default.removeItem(at: c.url)
                        captured = nil
                        controller.resetCapture()
                        stage = .camera
                    }, onConfirm: {
                        stage = .photoAdd
                    })
                }
            case .photoAdd:
                if let c = captured {
                    PhotoAddPage(capture: c)
                }
            }
        }
        .onAppear {
            locator.request()
        }
        .onChange(of: controller.lastCapture?.id) { _ in
            guard let c = controller.lastCapture else { return }
            captured = c
            stage = .preview
        }
    }
}

@MainActor
private struct CameraStageView: View {
    @ObservedObject var controller: CameraController
    @ObservedObject private var locator = UserLocation.shared
    let onExit: () -> Void

    @State private var hintVisible = false
    @State private var hintTask: Task<Void, Never>?
    @State private var pressing = false
    @State private var holdFired = false
    @State private var holdTask: Task<Void, Never>?
    @State private var showPermissionAlert = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if controller.isAuthorized {
                CameraPreview(session: controller.session, position: controller.position)
                    .ignoresSafeArea()
            } else if controller.denied {
                permissionDenied
            } else {
                ProgressView("正在打开相机…")
                    .tint(.white)
                    .foregroundColor(.white)
            }

            VStack(spacing: 0) {
                topBar
                if locator.denied {
                    locationNotice
                        .padding(.top, 6)
                }
                Spacer(minLength: 0)
                bottomControls
            }

            if controller.isRecording {
                VStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                        Text(timeText(controller.recordingSeconds))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .padding(.top, 64)
                    Spacer()
                }
            }

            if let err = controller.errorMessage {
                VStack {
                    Spacer()
                    Text(err)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.72))
                        .clipShape(Capsule())
                        .padding(.bottom, 168)
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            controller.start()
            scheduleHint()
        }
        .onDisappear {
            hintTask?.cancel()
            holdTask?.cancel()
            controller.stop()
        }
        .alert("相机没打开", isPresented: $showPermissionAlert) {
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请在「设置 → 隐私与安全性 → 相机」里允许小包钓点使用相机。")
        }
    }

    private var topBar: some View {
        HStack {
            Button(action: onExit) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.38))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(controller.isRecording || controller.capturing)
            .accessibilityLabel("退出拍照")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var locationNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "location.slash.fill")
                .font(.system(size: 11.5, weight: .semibold))
            Text("未开启定位权限，拍摄的素材无法自动生成钓点")
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.58))
        .clipShape(Capsule())
        .padding(.horizontal, 20)
    }

    private var bottomControls: some View {
        VStack(spacing: 16) {
            if controller.isRecording, let notice = controller.recordingNotice {
                Text(notice)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.62))
                    .clipShape(Capsule())
                    .transition(.opacity)
            }

            if hintVisible {
                Text("轻触拍照，按住摄像")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.5))
                    .clipShape(Capsule())
                    .transition(.opacity)
            }

            HStack {
                Button {
                    controller.toggleFlash()
                } label: {
                    Image(systemName: controller.flashOn ? "bolt.fill" : "bolt.slash.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(controller.flashOn ? Theme.accent : .white)
                        .frame(width: 44, height: 44)
                        .background(Color.black.opacity(0.38))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isRecording || controller.capturing)
                .accessibilityLabel(controller.flashOn ? "关闭闪光灯" : "打开闪光灯")

                Spacer()

                shutterButton

                Spacer()

                Button {
                    controller.flipCamera()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.black.opacity(0.38))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isRecording || controller.capturing)
                .accessibilityLabel("翻转摄像头")
            }
            .padding(.horizontal, 28)
        }
        .padding(.bottom, 26)
        .animation(.easeOut(duration: 0.2), value: hintVisible)
    }

    private var shutterButton: some View {
        ZStack {
            Circle()
                .stroke(Color.white, lineWidth: 4)
                .frame(width: 76, height: 76)
            if controller.isRecording {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.red)
                    .frame(width: 32, height: 32)
            } else {
                Circle()
                    .fill(Color.white)
                    .frame(width: 62, height: 62)
                    .opacity(controller.capturing ? 0.55 : 1)
            }
        }
        .frame(width: 84, height: 84)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in beginPress() }
                .onEnded { _ in endPress() }
        )
        .accessibilityLabel("拍照或录像")
    }

    private func beginPress() {
        guard controller.isAuthorized, !pressing, !controller.capturing, !controller.isRecording else { return }
        pressing = true
        holdFired = false
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, pressing else { return }
            holdFired = true
            controller.startRecording()
        }
    }

    private func endPress() {
        guard pressing || holdFired || controller.isRecording else { return }
        pressing = false
        holdTask?.cancel()
        holdTask = nil
        if holdFired {
            holdFired = false
            if controller.isRecording { controller.stopRecording() }
        } else {
            controller.capturePhoto()
        }
    }

    private func scheduleHint() {
        hintTask?.cancel()
        hintVisible = false
        hintTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { hintVisible = true }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { hintVisible = false }
        }
    }

    private func timeText(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%02d:%02d", m, s)
    }

    private var permissionDenied: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 34))
                .foregroundColor(.white.opacity(0.7))
            Text("需要相机权限才能拍照")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
            Button {
                showPermissionAlert = true
            } label: {
                Text("去设置")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .frame(height: 38)
                    .background(Theme.primary)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}

@MainActor
private struct CameraPreviewStage: View {
    let capture: CameraCapture
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @State private var player: AVPlayer?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if capture.isVideo {
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ProgressView().tint(.white)
                }
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }

            VStack {
                Spacer()
                HStack(spacing: 14) {
                    Button(action: onCancel) {
                        Text("取消")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Color.white.opacity(0.2))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button(action: onConfirm) {
                        Text("确定")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Theme.primary)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 26)
            }
        }
        .onAppear {
            if capture.isVideo {
                let p = AVPlayer(url: capture.url)
                player = p
                p.play()
            } else if let img = UIImage(contentsOfFile: capture.url.path) {
                image = img
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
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

        let ext = capture.isVideo ? "mov" : "jpg"
        let mime = capture.isVideo ? "video/quicktime" : "image/jpeg"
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
            app.showToast(SyncService.shared.localOnly ? "已保存到本机" : "已添加钓点「\(unique)」")
        } else {
            app.showToast(SyncService.shared.localOnly ? "已保存到本机，正在查询钓点名称…" : "已添加钓点，正在查询钓点名称…")
        }
        dismiss()
    }
}
