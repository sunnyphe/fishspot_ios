import SwiftUI
import UIKit

final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, UIImage>()

    private init() { cache.countLimit = 240 }

    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func store(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}

/// 带内存缓存的远程图片（/uploads/* 需要签名参数，URL 里已带 t=）
struct RemoteImage: View {
    let url: URL?
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Theme.chipBg.opacity(0.55)
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if failed {
                Image(systemName: "photo")
                    .font(.system(size: 20))
                    .foregroundColor(Theme.ink2.opacity(0.6))
            } else {
                ProgressView().scaleEffect(0.7)
            }
        }
        .task(id: url) {
            image = nil
            failed = false
            guard let url = url else { failed = true; return }
            if let cached = ImageCache.shared.image(for: url) {
                image = cached
                return
            }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                if let img = UIImage(data: data) {
                    ImageCache.shared.store(img, for: url)
                    image = img
                } else {
                    failed = true
                }
            } catch {
                failed = true
            }
        }
    }
}
