import UIKit

/// 应用图标的本地缓存：连上过一次 Mac 就存下来，以后打开 App 立刻显示，不用等连接。
enum IconCache {
    private static let queue = DispatchQueue(label: "app.remo.icons", qos: .utility)

    private static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AppIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func file(for bundleID: String) -> URL {
        let safe = bundleID.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return directory.appendingPathComponent(safe).appendingPathExtension("png")
    }

    /// 启动时读出全部缓存（几十个小 PNG，很快）
    static func loadAll() -> [String: UIImage] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var out: [String: UIImage] = [:]
        for url in files where url.pathExtension == "png" {
            if let img = UIImage(contentsOfFile: url.path) {
                out[url.deletingPathExtension().lastPathComponent] = img
            }
        }
        return out
    }

    static func save(_ data: Data, for bundleID: String) {
        let url = file(for: bundleID)
        queue.async { try? data.write(to: url, options: .atomic) }
    }
}
