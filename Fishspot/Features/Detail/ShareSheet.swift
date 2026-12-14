import SwiftUI
import UIKit

/// 系统分享面板：把钓点公开分享链接（24 小时有效的 /s/{token} 网页）交给 iOS 原生分享。
/// 微信、钉钉、QQ 等已安装的 IM 会出现在面板里，由系统负责唤起对应 App；
/// 微信聊天卡片标题/描述/logo 来自分享页的服务端渲染 meta。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
