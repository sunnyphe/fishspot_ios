import UIKit

/// 素材方向元数据：rotation = 顺时针 90° 的整数倍（0–3），flip = 水平翻转。
/// 只记录用户在 App 内手动调整的方向，不改写原始文件；展示与保存时统一按此变换。
enum MediaTransform {
    static func normalize(_ rotation: Int?) -> Int {
        let r = (rotation ?? 0) % 4
        return r < 0 ? r + 4 : r
    }

    static func isIdentity(rotation: Int?, flip: Int?) -> Bool {
        normalize(rotation) == 0 && (flip ?? 0) == 0
    }

    /// 显示变换 T = F^flip · R(rotation)：先绕中心顺时针旋转 rotation 个 90°，
    /// 再按 flip 做水平翻转（与 CoreGraphics 变换调用顺序一致）。
    static func apply(_ image: UIImage, rotation: Int?, flip: Int?) -> UIImage {
        let turns = normalize(rotation)
        let shouldFlip = (flip ?? 0) != 0
        guard turns != 0 || shouldFlip else { return image }
        // image.size 不随 EXIF 方向旋转：左右朝向的图片先换算成实际显示尺寸，
        // 否则旋转后会按错误的宽高裁剪或变形。
        let rawSize = image.size
        let swapAxes: Bool
        switch image.imageOrientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            swapAxes = true
        default:
            swapAxes = false
        }
        let size = swapAxes
            ? CGSize(width: rawSize.height, height: rawSize.width)
            : rawSize
        guard size.width > 0, size.height > 0 else { return image }
        let outSize = turns % 2 == 1
            ? CGSize(width: size.height, height: size.width)
            : size
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: outSize, format: format).image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: outSize.width / 2, y: outSize.height / 2)
            if shouldFlip { c.scaleBy(x: -1, y: 1) }
            c.rotate(by: CGFloat(turns) * .pi / 2)
            image.draw(in: CGRect(x: -size.width / 2, y: -size.height / 2,
                                  width: size.width, height: size.height))
        }
    }

    /// 对当前显示画面再按一次顺时针旋转（屏幕坐标系）。
    /// 当前显示为 F^f·R(r)，左侧再乘 R(c)：
    /// f=0 时 R(c)R(r)=R(r+c)；f=1 时 R(c)F = F·R(-c)，所以旋转方向在翻转后取反。
    static func rotated(rotation: Int?, flip: Int?, clockwiseTurns: Int) -> (rotation: Int, flip: Int) {
        let f = (flip ?? 0) != 0 ? 1 : 0
        let delta = f == 1 ? -clockwiseTurns : clockwiseTurns
        return (normalize(normalize(rotation) + delta), f)
    }

    /// 对当前显示画面再做一次水平翻转（屏幕左右方向）。
    /// 当前显示为 F^f·R(r)，左侧再乘 F：F·F^f·R(r) = F^(1-f)·R(r)。
    static func flippedHorizontally(rotation: Int?, flip: Int?) -> (rotation: Int, flip: Int) {
        (normalize(rotation), (flip ?? 0) != 0 ? 0 : 1)
    }
}
