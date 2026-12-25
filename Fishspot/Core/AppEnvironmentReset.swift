import Foundation

/// 生产版与测试版共用同一份代码和本地存储路径。拆分双 App 后，生产版沿用旧
/// Bundle ID，会继承旧版本（只连测试环境）留下的本地相册、上传队列和登录态；
/// 两个环境的账号 id 还可能相同，直接沿用会把测试数据同步到生产。
/// 启动时按当前构建连接的环境打标，环境变化或首次升级到双版本时清空本地数据。
enum AppEnvironmentReset {
    private static let markerKey = "fs_storage_env"

    static func resetIfNeeded() {
        let info = Bundle.main.infoDictionary ?? [:]
        let api = (info["FS_API_BASE"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let variant = (info["FS_APP_VARIANT"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let current = "\(variant)|\(api)"
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: markerKey)
        if previous == current { return }
        clearLocalData(defaults: defaults)
        defaults.set(current, forKey: markerKey)
    }

    /// 注销账号成功后清空本机全部数据（相册缓存、素材、队列、登录态等），
    /// 保留环境标记，避免下次启动重复执行环境迁移清理。
    static func resetLocalDataForAccountDeletion() {
        let defaults = UserDefaults.standard
        let marker = defaults.string(forKey: markerKey)
        clearLocalData(defaults: defaults)
        if let marker {
            defaults.set(marker, forKey: markerKey)
        }
    }

    private static func clearLocalData(defaults: UserDefaults) {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first

        let supportDirs = [
            "FishspotSync", "FishspotOriginals", "FishspotUploadQueue",
            "FishspotShare", "FishspotDebugLog",
        ]
        for name in supportDirs {
            if let url = appSupport?.appendingPathComponent(name, isDirectory: true) {
                try? fm.removeItem(at: url)
            }
        }
        let cacheDirs = [
            "FishspotLocalPosters", "FishspotSharePosters", "FishspotShareRender",
        ]
        for name in cacheDirs {
            if let url = caches?.appendingPathComponent(name, isDirectory: true) {
                try? fm.removeItem(at: url)
            }
        }
        Keychain.delete("fs_token")
        Keychain.delete("fs_bio_token")
        if let bundleId = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: bundleId)
        }
    }
}
