import SwiftUI
import UIKit

/// 系统分享面板：把钓点文案与封面图交给 iOS 原生分享。
/// 微信、钉钉、QQ 等已安装的 IM 会出现在面板里，由系统负责唤起对应 App。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
