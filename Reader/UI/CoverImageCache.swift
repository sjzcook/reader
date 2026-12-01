import UIKit

/// 封面解码缓存。
///
/// 书架每次重算 body（搜索、排序、进度刷新、从阅读页返回后刷新书库）都会
/// 重新 `UIImage(contentsOfFile:)`：一次磁盘读 + 一次解码，整屏书卡反复做，
/// 就是肉眼可见的掉帧。这里按路径缓存解码后的图片，收到内存警告再清空。
final class CoverImageCache {

    static let shared = CoverImageCache()

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 80
        // 按解码后的字节数计，别让一堆大封面把内存撑爆
        cache.totalCostLimit = 48 * 1024 * 1024

        // 单例活到 App 结束，不需要移除观察者
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            CoverImageCache.shared.clear()
        }
    }

    func image(at url: URL) -> UIImage? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) { return cached }

        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: key, cost: image.decodedByteCount)
        return image
    }

    func clear() {
        cache.removeAllObjects()
    }
}

private extension UIImage {
    /// 解码后占用的字节数估算，只用于给 NSCache 限制容量。
    var decodedByteCount: Int {
        guard let cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }
}
