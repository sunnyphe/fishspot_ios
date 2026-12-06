import SwiftUI
import AVFoundation
import AVKit

/// 视频播放面：负责签名续期、首帧就绪前用封面占位、失败可点重试。
///
/// 直接用 `VideoPlayer(player: AVPlayer(url: …))` 的写法有两个坑：
/// 1) URL 里的 `t=` 签名 24 小时过期，过期后播放器只报一个含糊的失败；
/// 2) 首帧出来之前是一片黑，用户会以为「没加载」。
struct VideoSurface: View {
    let path: String?
    let poster: String?
    /// 还没上传完的视频：本机原片路径，直接播，不用等上传也不用签名
    var localURL: URL? = nil
    /// 本机封面（首帧），远程封面还没有时先用它占位
    var posterLocal: String? = nil

    @State private var player: AVPlayer?
    @State private var errorText: String?
    @State private var attempt = 0

    var body: some View {
        ZStack {
            Color.black

            if let player = player {
                VideoPlayer(player: player)
            } else {
                // 未就绪：先显示封面，视觉上不是黑屏
                if (poster?.isEmpty == false) || (posterLocal?.isEmpty == false) {
                    RemoteImage(path: poster, contentMode: .fit, localPath: posterLocal)
                        .opacity(0.85)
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
                } else {
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("视频加载中…")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(Color.black.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .task(id: "\(localURL?.path ?? "")|\(path ?? "")|\(attempt)") {
            await prepare()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func prepare() async {
        player?.pause()
        player = nil
        errorText = nil

        // 1) 本机原片优先：刚导入、还在排队的视频，用户点开就该立刻播
        if let local = localURL, FileManager.default.fileExists(atPath: local.path) {
            let asset = AVURLAsset(url: local)
            if (try? await asset.load(.isPlayable)) == true {
                let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                p.play()
                player = p
                return
            }
        }

        guard let path = path, !path.isEmpty else {
            errorText = "这个素材没有可播放的视频"
            return
        }

        // 签名临近过期先续签，避免播到一半 403
        await APIClient.shared.ensureFreshMediaToken()

        for i in 0..<2 {
            guard let url = APIClient.shared.mediaURL(path) else {
                errorText = "视频地址无效"
                return
            }
            do {
                let asset = AVURLAsset(url: url)
                let playable = try await asset.load(.isPlayable)
                guard playable else {
                    errorText = "视频格式无法播放"
                    return
                }
                let item = AVPlayerItem(asset: asset)
                let p = AVPlayer(playerItem: item)
                p.play()
                player = p
                return
            } catch {
                if i == 0 {
                    // 可能是签名过期，续签再试一次
                    await APIClient.shared.refreshMediaToken()
                    continue
                }
                errorText = "视频加载失败：\(shortReason(error))"
            }
        }
    }

    private func shortReason(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "网络未连接"
            case NSURLErrorTimedOut: return "连接超时"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return "无法连接服务器"
            default: return "网络错误 \(ns.code)"
            }
        }
        return error.localizedDescription
    }
}
