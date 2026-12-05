import SwiftUI
import UIKit

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() { cache.countLimit = 400 }

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func store(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }
}

/// 带内存缓存的远程图片。
///
/// 入参是**素材路径**（`/uploads/x.jpg` 或裸文件名），不是 URL：
/// 签名参数 `t=` 会随 mediaToken 续签变化，用路径做 key 才能命中同一张图的缓存。
struct RemoteImage: View {
    let path: String?
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var errorText: String?
    @State private var attempt = 0

    private var cacheKey: String { path ?? "" }

    var body: some View {
        ZStack {
            Theme.chipBg.opacity(0.55)
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if let text = errorText {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                    Text(text)
                        .font(.system(size: 10))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 6)
                }
                .foregroundColor(Theme.ink2.opacity(0.85))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture { attempt += 1 }
            } else {
                ProgressView().scaleEffect(0.7)
            }
        }
        .task(id: "\(cacheKey)|\(attempt)") {
            await load()
        }
    }

    private func load() async {
        guard let path = path, !path.isEmpty else {
            image = nil
            errorText = "无素材"
            return
        }
        if let cached = ImageCache.shared.image(for: cacheKey) {
            image = cached
            errorText = nil
            return
        }
        image = nil
        errorText = nil
        do {
            let data = try await APIClient.shared.mediaData(path: path)
            if let img = UIImage(data: data) {
                ImageCache.shared.store(img, for: cacheKey)
                image = img
                errorText = nil
            } else {
                errorText = "图片解析失败，点此重试"
            }
        } catch {
            errorText = "\(error.localizedDescription)\n点此重试"
        }
    }
}
