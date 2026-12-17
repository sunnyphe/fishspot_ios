import Foundation

/// 本机媒体缓存按账号归属统计。
///
/// 现有目录是跨账号共享的：原片在 `FishspotOriginals/<mediaUuid>.<ext>`，
/// 兼容预览在 `FishspotLocalPosters/`，未传完队列在 `FishspotUploadQueue/<taskId>.<ext>`。
/// 每个账号的快照/队列清单会记录自己有哪些素材，所以只要把各账号清单里的 uuid 与
/// 图片路径 key 汇总起来，就能把「当前账号」和「其他登录过的账号」占用的文件拆开。
///
/// 「我的 → 本地缓存」里：
/// - 原图 / 原片、兼容预览只统计当前账号（无法归属的历史残留仍算当前，避免凭空消失）；
/// - 其他账号占用的媒体单独列为「其他账号媒体占用」，可一键清理。
struct AccountCacheBreakdown {
    var originals = MediaCacheUsage()
    var previews = MediaCacheUsage()
    var other = MediaCacheUsage()
    var otherAccountCount = 0
    /// 清理当前账号缓存时需要保留的其他账号文件（去扩展名的文件名 / 媒体 uuid）
    var otherOriginalStems = Set<String>()
    var otherPreviewStems = Set<String>()
    var otherQueueFileNames = Set<String>()

    static let empty = AccountCacheBreakdown()
}

enum AccountMediaCache {
    private static let knownKey = "fs_known_account_ids"
    private static let fm = FileManager.default

    private struct AccountKeys {
        var uuids = Set<String>()
        var previewKeys = Set<String>()
        var taskFileNames = Set<String>()
    }

    // MARK: - 账号历史

    /// 登录/启动恢复时记录本机登录过的账号；退出登录也不清除，用来识别其他账号缓存。
    static func recordAccount(_ id: Int) {
        guard id > 0 else { return }
        var ids = recordedAccountIds()
        if ids.insert(id).inserted {
            UserDefaults.standard.set(ids.sorted(), forKey: knownKey)
        }
    }

    private static func recordedAccountIds() -> Set<Int> {
        let raw = UserDefaults.standard.array(forKey: knownKey) ?? []
        return Set(raw.compactMap { ($0 as? NSNumber)?.intValue ?? ($0 as? Int) })
    }

    private static var syncDir: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("FishspotSync", isDirectory: true)
    }

    private static func accountId(in fileName: String, prefix: String) -> Int? {
        guard fileName.hasPrefix(prefix), fileName.hasSuffix(".json") else { return nil }
        let mid = fileName.dropFirst(prefix.count).dropLast(".json".count)
        return Int(mid)
    }

    private static func allKnownAccountIds() -> Set<Int> {
        var ids = recordedAccountIds()
        let syncNames = (try? fm.contentsOfDirectory(atPath: syncDir.path)) ?? []
        for name in syncNames {
            if let id = accountId(in: name, prefix: "entities-") { ids.insert(id) }
        }
        let uploadNames = (try? fm.contentsOfDirectory(atPath: UploadStore.shared.directoryURL.path)) ?? []
        for name in uploadNames {
            if let id = accountId(in: name, prefix: "tasks-") { ids.insert(id) }
        }
        return ids
    }

    // MARK: - 账号拥有的媒体索引

    private static func loadKeys(accountId: Int) -> AccountKeys {
        var keys = AccountKeys()

        // 同步快照：spots/media 里记录了素材 uuid 与各派生文件路径
        let snapURL = syncDir.appendingPathComponent("entities-\(accountId).json")
        if let data = try? Data(contentsOf: snapURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let media = obj["media"] as? [[String: Any]] {
            for m in media {
                if let u = m["uuid"] as? String, !u.isEmpty { keys.uuids.insert(u) }
                for key in ["storageKey", "thumbKey", "viewKey", "posterKey"] {
                    if let path = m[key] as? String,
                       let cacheKey = LocalPreview.photoCacheKey(path: path), !cacheKey.isEmpty {
                        keys.previewKeys.insert(cacheKey)
                    }
                }
            }
        }

        // 上传队列清单：记录任务 id/ext（队列原片文件名）与 mediaUuid
        let tasksURL = UploadStore.shared.directoryURL.appendingPathComponent("tasks-\(accountId).json")
        if let data = try? Data(contentsOf: tasksURL),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for t in arr {
                if let u = t["mediaUuid"] as? String, !u.isEmpty { keys.uuids.insert(u) }
                if let id = t["id"] as? String, let ext = t["ext"] as? String, !id.isEmpty {
                    keys.taskFileNames.insert("\(id).\(ext.lowercased())")
                }
            }
        }
        return keys
    }

    // MARK: - 占用统计

    private static func add(_ size: Int64, isVideo: Bool, to usage: inout MediaCacheUsage) {
        usage.count += 1
        usage.bytes += size
        if isVideo { usage.videos += 1 } else { usage.photos += 1 }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let v = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return Int64(v ?? 0)
    }

    static func breakdown(currentAccountId: Int?) -> AccountCacheBreakdown {
        var result = AccountCacheBreakdown()
        var allIds = allKnownAccountIds()
        if let cur = currentAccountId { allIds.insert(cur) }

        var keysByAccount: [Int: AccountKeys] = [:]
        for id in allIds { keysByAccount[id] = loadKeys(accountId: id) }

        let currentKeys = currentAccountId.map { keysByAccount[$0] ?? AccountKeys() } ?? AccountKeys()
        var otherUUIDs = Set<String>()
        var otherPreviewKeys = Set<String>()
        var otherTaskFiles = Set<String>()
        var otherIds = Set<Int>()
        for id in allIds where id != currentAccountId {
            guard let k = keysByAccount[id] else { continue }
            otherIds.insert(id)
            otherUUIDs.formUnion(k.uuids)
            otherPreviewKeys.formUnion(k.previewKeys)
            otherTaskFiles.formUnion(k.taskFileNames)
        }
        let hasOtherAccount = !otherIds.isEmpty

        var foundOtherUUIDs = Set<String>()
        var foundOtherKeys = Set<String>()
        var foundOtherTaskFiles = Set<String>()

        // 1) 原图 / 原片
        let originalDir = OriginalStore.directoryURL
        if let names = try? fm.contentsOfDirectory(atPath: originalDir.path) {
            for name in names where !name.hasPrefix(".") {
                let url = originalDir.appendingPathComponent(name)
                let stem = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension.lowercased()
                let isVideo = OriginalStore.videoExts.contains(ext)
                let size = fileSize(url)
                let isOther = hasOtherAccount
                    && otherUUIDs.contains(stem)
                    && !currentKeys.uuids.contains(stem)
                if isOther {
                    add(size, isVideo: isVideo, to: &result.other)
                    result.otherOriginalStems.insert(stem)
                    foundOtherUUIDs.insert(stem)
                } else {
                    add(size, isVideo: isVideo, to: &result.originals)
                }
            }
        }

        // 2) 兼容预览（<uuid>.jpg / v-<uuid>.mp4 / p-<pathKey>.jpg）
        let previewDir = LocalPreview.cacheDirectoryURL
        if let names = try? fm.contentsOfDirectory(atPath: previewDir.path) {
            for name in names where !name.hasPrefix(".") {
                let url = previewDir.appendingPathComponent(name)
                let stem = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension.lowercased()
                let size = fileSize(url)
                var isOther = false
                var matchedUUID: String?
                var matchedKey: String?
                if stem.hasPrefix("p-") {
                    let key = String(stem.dropFirst(2))
                    matchedKey = key
                    isOther = hasOtherAccount
                        && otherPreviewKeys.contains(key)
                        && !currentKeys.previewKeys.contains(key)
                } else if stem.hasPrefix("v-") {
                    let uuid = String(stem.dropFirst(2))
                    matchedUUID = uuid
                    isOther = hasOtherAccount
                        && otherUUIDs.contains(uuid)
                        && !currentKeys.uuids.contains(uuid)
                } else {
                    matchedUUID = stem
                    isOther = hasOtherAccount
                        && otherUUIDs.contains(stem)
                        && !currentKeys.uuids.contains(stem)
                }
                let isVideo = stem.hasPrefix("v-") || OriginalStore.videoExts.contains(ext)
                if isOther {
                    add(size, isVideo: isVideo, to: &result.other)
                    result.otherPreviewStems.insert(stem)
                    if let u = matchedUUID { foundOtherUUIDs.insert(u) }
                    if let k = matchedKey { foundOtherKeys.insert(k) }
                } else {
                    add(size, isVideo: isVideo, to: &result.previews)
                }
            }
        }

        // 3) 其他账号未传完上传队列里的原片
        if hasOtherAccount {
            var payloadOwner: [String: Int] = [:]
            for (id, k) in keysByAccount {
                for f in k.taskFileNames { payloadOwner[f] = id }
            }
            let queueDir = UploadStore.shared.directoryURL
            let names = (try? fm.contentsOfDirectory(atPath: queueDir.path)) ?? []
            for name in names where !name.hasPrefix(".") {
                guard !name.hasPrefix("tasks-"), !name.hasSuffix(".tmp") else { continue }
                guard let owner = payloadOwner[name], owner != currentAccountId, otherIds.contains(owner) else { continue }
                let url = queueDir.appendingPathComponent(name)
                let ext = (name as NSString).pathExtension.lowercased()
                add(fileSize(url), isVideo: OriginalStore.videoExts.contains(ext), to: &result.other)
                result.otherQueueFileNames.insert(name)
                foundOtherTaskFiles.insert(name)
            }
        }

        result.otherAccountCount = otherIds.filter { id in
            guard let k = keysByAccount[id] else { return false }
            return !k.uuids.isDisjoint(with: foundOtherUUIDs)
                || !k.previewKeys.isDisjoint(with: foundOtherKeys)
                || !k.taskFileNames.isDisjoint(with: foundOtherTaskFiles)
        }.count
        return result
    }

    // MARK: - 清理其他账号媒体

    /// 清理所有非当前账号在本机占用的媒体文件。
    /// 只删原片/预览/队列原片；其他账号的账号数据与当前账号的本地素材不受影响。
    static func clearOtherAccounts(currentAccountId: Int?) {
        let b = breakdown(currentAccountId: currentAccountId)
        guard b.other.count > 0 else { return }

        let originalDir = OriginalStore.directoryURL
        if let names = try? fm.contentsOfDirectory(atPath: originalDir.path) {
            for name in names {
                let stem = (name as NSString).deletingPathExtension
                guard b.otherOriginalStems.contains(stem) else { continue }
                try? fm.removeItem(at: originalDir.appendingPathComponent(name))
            }
        }

        let previewDir = LocalPreview.cacheDirectoryURL
        if let names = try? fm.contentsOfDirectory(atPath: previewDir.path) {
            for name in names {
                let stem = (name as NSString).deletingPathExtension
                guard b.otherPreviewStems.contains(stem) else { continue }
                try? fm.removeItem(at: previewDir.appendingPathComponent(name))
            }
        }

        let queueDir = UploadStore.shared.directoryURL
        if !b.otherQueueFileNames.isEmpty {
            for name in b.otherQueueFileNames {
                try? fm.removeItem(at: queueDir.appendingPathComponent(name))
            }
            // 其他账号队列清单里已经失去原片的待传任务一并移除，避免下次登录空转重试
            let names = (try? fm.contentsOfDirectory(atPath: queueDir.path)) ?? []
            for name in names {
                guard let accId = accountId(in: name, prefix: "tasks-"), accId != currentAccountId else { continue }
                let url = queueDir.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: url),
                      var arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
                let before = arr.count
                arr.removeAll { t in
                    guard let id = t["id"] as? String, let ext = t["ext"] as? String else { return false }
                    return b.otherQueueFileNames.contains("\(id).\(ext.lowercased())")
                }
                if arr.count != before,
                   let out = try? JSONSerialization.data(withJSONObject: arr) {
                    try? out.write(to: url, options: .atomic)
                }
            }
        }
    }
}
