import AVFoundation
import AVKit
import SwiftUI

/// 视频播放面：本机文件直接播，远端边下边播，封面压在上面等首帧。
///
/// 三个必须绕开的坑：
/// 1) **不要 await `load(.isPlayable)` 再建播放器**：远端 URL 上这一步要拉 moov、
///    握手、拿首包，常常一两秒甚至更久，界面就一直停在「视频加载中…」。
///    直接 `AVPlayer(url:)` + `play()`，播放器自己在后台把首帧解出来；
/// 2) **本机文件优先**：详情页播的是 `LocalPreview` 里的 720p 压缩版（或队列里的原片），
///    纯磁盘读，点开即播；
/// 3) **签名会过期**（`t=` 24 小时）：首帧迟迟不来时续签一次重试。
///
/// 相册详情内的播放默认静音，只保留画面；全屏查看器里再开声音并切到 playback。
/// 控件默认隐藏，点一下视频画面后出现：投屏 / 音量 / 播放暂停 / 前后 10 秒 / 进度 / 全屏。
struct VideoSurface: View {
    /// 远程地址（压缩版优先；「原图」模式下传原片）
    let path: String?
    /// 远程封面（视频首帧）
    let poster: String?
    /// 本机文件：压缩版 mp4，或还没上传完时队列里的原片
    var localURL: URL? = nil
    /// 本机封面（首帧）
    var posterLocal: String? = nil
    /// TabView 会把相邻页也建出来：非当前页不建播放器，
    /// 免得三四个 AVPlayer 抢解码器、抢带宽，谁都没能立刻播起来
    var isActive: Bool = true
    /// 点控件里的「全屏」进入全屏查看器
    var onFullscreen: (() -> Void)? = nil

    @StateObject private var model = InlineVideoModel()
    @State private var attempt = 0
    @State private var controlsVisible = false
    @State private var hideTask: Task<Void, Never>?

    private var hasPoster: Bool {
        (poster?.isEmpty == false) || (posterLocal?.isEmpty == false)
    }

    var body: some View {
        ZStack {
            Color.black

            if let player = model.player {
                PlayerLayerView(player: player)
                    .allowsHitTesting(false)
            }

            if model.player == nil || model.waiting {
                if hasPoster {
                    RemoteImage(path: poster, contentMode: .fit, localPath: posterLocal)
                        .opacity(model.player == nil ? 0.95 : 0.9)
                        .allowsHitTesting(false)
                }
                if model.waiting && !hasPoster {
                    ProgressView().tint(.white)
                }
            }

            if let text = model.errorText {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 22, weight: .semibold))
                    Text(text)
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Text("点此重试")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.accent)
                }
                .foregroundColor(.white.opacity(0.85))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.45))
                .contentShape(Rectangle())
                .onTapGesture { attempt += 1 }
            } else {
                // 点画面显示 / 隐藏控件（全屏按钮也随其他控件一起出现）
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { toggleControls() }

                if controlsVisible {
                    controlsOverlay
                        .transition(.opacity)
                }
            }
        }
        .task(id: taskKey) {
            await model.prepare(localURL: localURL, path: path, isActive: isActive)
        }
        .onChange(of: isActive) { active in
            if !active {
                hideTask?.cancel()
                hideTask = nil
                controlsVisible = false
                model.stop()
            }
        }
        .onChange(of: model.isPlaying) { playing in
            if controlsVisible {
                if playing { scheduleHide() }
                else { hideTask?.cancel() }
            }
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
            controlsVisible = false
            model.stop()
        }
    }

    private var taskKey: String {
        "\(localURL?.path ?? "")|\(path ?? "")|\(isActive)|\(attempt)"
    }

    // MARK: - 控件

    private var controlsOverlay: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.52), location: 0),
                    .init(color: Color.black.opacity(0.0), location: 0.32),
                    .init(color: Color.black.opacity(0.0), location: 0.58),
                    .init(color: Color.black.opacity(0.62), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack {
                HStack(spacing: 6) {
                    Spacer(minLength: 0)

                    Button {
                        model.toggleMute()
                        touchControls()
                    } label: {
                        Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.black.opacity(0.38))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.isMuted ? "取消静音" : "静音")

                    AirPlayRoutePicker()
                        .frame(width: 32, height: 32)
                        .background(Color.black.opacity(0.38))
                        .clipShape(Circle())

                    Button {
                        hideTask?.cancel()
                        withAnimation(.easeOut(duration: 0.15)) { controlsVisible = false }
                        model.stop()
                        onFullscreen?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 11, weight: .semibold))
                            Text("全屏")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全屏播放")
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)

                Spacer()
            }

            HStack(spacing: 24) {
                Button {
                    model.skip(by: -10)
                    touchControls()
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(model.player == nil)
                .accessibilityLabel("后退10秒")

                Button {
                    model.togglePlay()
                    touchControls()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 54, height: 54)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .disabled(model.player == nil)
                .accessibilityLabel(model.isPlaying ? "暂停" : "播放")

                Button {
                    model.skip(by: 10)
                    touchControls()
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(model.player == nil)
                .accessibilityLabel("前进10秒")
            }

            VStack {
                Spacer()
                HStack(spacing: 8) {
                    Text(timeText(model.currentTime))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .monospacedDigit()
                        .frame(width: 36, alignment: .trailing)

                    Slider(
                        value: $model.currentTime,
                        in: 0...max(model.duration, 0.1),
                        onEditingChanged: { editing in
                            if editing {
                                model.beginScrub()
                                hideTask?.cancel()
                            } else {
                                model.endScrub(to: model.currentTime)
                                touchControls()
                            }
                        }
                    )
                    .tint(Theme.primary)
                    .disabled(model.duration <= 0 || model.player == nil)

                    Text(timeText(model.duration))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .monospacedDigit()
                        .frame(width: 36, alignment: .leading)
                }
                .padding(.horizontal, 12)
                // 让开底部「原图」与页码角标
                .padding(.bottom, 38)
            }
        }
    }

    private func toggleControls() {
        if controlsVisible {
            hideTask?.cancel()
            withAnimation(.easeOut(duration: 0.15)) { controlsVisible = false }
        } else {
            withAnimation(.easeOut(duration: 0.15)) { controlsVisible = true }
            scheduleHide()
        }
    }

    private func touchControls() {
        withAnimation(.easeOut(duration: 0.15)) { controlsVisible = true }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard model.isPlaying else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_800_000_000)
            guard !Task.isCancelled else { return }
            if model.isPlaying {
                withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false }
            }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

private struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.backgroundColor = .clear
        v.tintColor = .white
        v.activeTintColor = UIColor(Theme.primary)
        v.prioritizesVideoDevices = true
        v.isAccessibilityElement = true
        v.accessibilityLabel = "投屏"
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

@MainActor
private final class InlineVideoModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var waiting = false
    @Published var errorText: String?
    @Published var isMuted = true

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var scrubbing = false

    func prepare(localURL: URL?, path: String?, isActive: Bool) async {
        stop(clearError: true)
        guard isActive else { return }

        // 1) 本机文件：立刻建播放器立刻播，中间不插任何 await
        if let local = localURL, FileManager.default.fileExists(atPath: local.path) {
            start(url: local)
            return
        }

        guard let path, !path.isEmpty else {
            errorText = "这个素材没有可播放的视频"
            return
        }

        // 签名临近过期先续签，避免播到一半 403
        await APIClient.shared.ensureFreshMediaToken()

        for i in 0..<2 {
            guard !Task.isCancelled else { stop(clearError: false); return }
            guard let url = APIClient.shared.mediaURL(path) else {
                errorText = "视频地址无效"
                return
            }
            start(url: url)
            if await waitUntilPlaying(seconds: i == 0 ? 10 : 6) {
                waiting = false
                return
            }
            if Task.isCancelled { stop(clearError: false); return }
            stop(clearError: true)
            if i == 0 {
                // 可能是签名过期或网络抖动：续签 + 重试一次
                await APIClient.shared.refreshMediaToken()
                continue
            }
            errorText = "视频加载失败，点此重试"
        }
    }

    private func start(url: URL) {
        let p = AVPlayer(url: url)
        // 相册详情内的视频一律静音播放；全屏查看器里才开声音
        p.isMuted = true
        isMuted = true
        p.volume = 1
        player = p
        waiting = true

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, let p = self.player else { return }
                if self.duration <= 0, let item = p.currentItem {
                    let d = item.duration.seconds
                    if d.isFinite, d > 0 { self.duration = d }
                }
                guard !self.scrubbing else { return }
                let t = time.seconds
                if t.isFinite {
                    let upper = self.duration > 0 ? self.duration : t
                    self.currentTime = max(0, min(t, upper))
                }
                self.isPlaying = p.timeControlStatus == .playing
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: p.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = false
                if self.duration > 0 { self.currentTime = self.duration }
            }
        }

        timeControlObservation = p.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = status == .playing
                if status == .playing { self.waiting = false }
            }
        }

        statusObservation = p.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let st = item.status
            let d = item.duration.seconds
            let err = item.error
            Task { @MainActor in
                guard let self else { return }
                if d.isFinite, d > 0 { self.duration = d }
                if st == .failed {
                    self.waiting = false
                    if self.errorText == nil { self.errorText = "视频加载失败，点此重试" }
                    if let err { DebugLog.warn("视频播放失败：\(err.localizedDescription)") }
                }
            }
        }

        p.play()
        isPlaying = true
    }

    private func waitUntilPlaying(seconds: Double) async -> Bool {
        guard let p = player else { return false }
        let steps = max(1, Int(seconds / 0.2))
        for _ in 0..<steps {
            if Task.isCancelled { return false }
            if p.timeControlStatus == .playing { return true }
            if let item = p.currentItem, item.status == .failed { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    func togglePlay() {
        guard let p = player else { return }
        if p.timeControlStatus == .playing {
            p.pause()
            isPlaying = false
        } else {
            if duration > 0, currentTime >= duration - 0.15 {
                p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                currentTime = 0
            }
            p.play()
            isPlaying = true
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
    }

    func skip(by seconds: Double) {
        guard let p = player else { return }
        let upper = duration > 0 ? duration : currentTime
        let target = max(0, min(currentTime + seconds, upper))
        currentTime = target
        p.seek(to: CMTime(seconds: target, preferredTimescale: 600),
               toleranceBefore: .zero,
               toleranceAfter: .zero)
    }

    func beginScrub() {
        scrubbing = true
    }

    func endScrub(to time: Double) {
        scrubbing = false
        let clamped = max(0, min(time, duration > 0 ? duration : time))
        currentTime = clamped
        guard let p = player else { return }
        p.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
               toleranceBefore: .zero,
               toleranceAfter: .zero)
    }

    func stop(clearError: Bool = true) {
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let e = endObserver {
            NotificationCenter.default.removeObserver(e)
        }
        endObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        player?.pause()
        player = nil
        isPlaying = false
        waiting = false
        scrubbing = false
        currentTime = 0
        duration = 0
        isMuted = true
        if clearError { errorText = nil }
    }
}
