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

    @State private var player: AVPlayer?
    @State private var errorText: String?
    /// 播放器已建、首帧还没出来：这时压着封面，不要黑屏也不要大字提示
    @State private var waiting = false
    @State private var attempt = 0

    private var hasPoster: Bool {
        (poster?.isEmpty == false) || (posterLocal?.isEmpty == false)
    }

    var body: some View {
        ZStack {
            Color.black

            if let player = player {
                VideoPlayer(player: player)
            }

            if player == nil || waiting {
                if hasPoster {
                    RemoteImage(path: poster, contentMode: .fit, localPath: posterLocal)
                        .opacity(player == nil ? 0.95 : 0.9)
                }
                if waiting && !hasPoster {
                    ProgressView().tint(.white)
                }
            }

            if let text = errorText {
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
            }
        }
        .task(id: taskKey) {
            await prepare()
        }
        .onChange(of: isActive) { active in
            if !active {
                player?.pause()
                player = nil
                waiting = false
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
            waiting = false
        }
    }

    private var taskKey: String {
        "\(localURL?.path ?? "")|\(path ?? "")|\(isActive)|\(attempt)"
    }

    private func prepare() async {
        player?.pause()
        player = nil
        errorText = nil
        waiting = false
        guard isActive else { return }

        // 1) 本机文件：立刻建播放器立刻播，中间不插任何 await
        if let local = localURL, FileManager.default.fileExists(atPath: local.path) {
            let p = AVPlayer(url: local)
            player = p
            p.play()
            return
        }

        guard let path = path, !path.isEmpty else {
            errorText = "这个素材没有可播放的视频"
            return
        }

        // 签名临近过期先续签，避免播到一半 403
        await APIClient.shared.ensureFreshMediaToken()

        for i in 0..<2 {
            guard !Task.isCancelled else { return }
            guard let url = APIClient.shared.mediaURL(path) else {
                errorText = "视频地址无效"
                return
            }
            let p = AVPlayer(url: url)
            player = p
            waiting = true
            p.play()
            if await waitUntilPlaying(p, seconds: i == 0 ? 10 : 6) {
                waiting = false
                return
            }
            p.pause()
            player = nil
            waiting = false
            if i == 0 {
                // 可能是签名过期或网络抖动：续签 + 重试一次
                await APIClient.shared.refreshMediaToken()
                continue
            }
            errorText = "视频加载失败，点此重试"
        }
    }

    /// 轮询 `timeControlStatus`：比 `load(.isPlayable)` 温和，也不会把界面挂住
    private func waitUntilPlaying(_ p: AVPlayer, seconds: Double) async -> Bool {
        let steps = max(1, Int(seconds / 0.2))
        for _ in 0..<steps {
            if Task.isCancelled { return false }
            if p.timeControlStatus == .playing { return true }
            if let item = p.currentItem, item.status == .failed { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }
}
