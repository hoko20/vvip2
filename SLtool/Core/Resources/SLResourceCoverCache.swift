import Foundation
import UIKit

/// APP 资源封面图缓存：内存 LRU，不落磁盘。
/// key 带 TabID，避免不同资源接口同 ID 的封面串图；同 key 并发请求去重，避免重复下载。
enum SLResourceCoverCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 100
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    private static let lock = NSLock()
    private static var inFlight: [String: Task<UIImage?, Never>] = [:]

    static func cached(key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    static func load(key: String, from url: URL) async -> UIImage? {
        if let hit = cached(key: key) { return hit }
        lock.lock()
        if let existing = inFlight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<UIImage?, Never> {
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
                  let image = UIImage(data: data) else { return nil }
            let cost = Int(max(1, image.size.width * image.size.height * 4))
            cache.setObject(image, forKey: key as NSString, cost: cost)
            return image
        }
        inFlight[key] = task
        lock.unlock()
        let image = await task.value
        lock.lock()
        inFlight.removeValue(forKey: key)
        lock.unlock()
        return image
    }
}
