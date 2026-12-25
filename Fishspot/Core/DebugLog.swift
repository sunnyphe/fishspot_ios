import Foundation

#if FS_ALLOW_DEBUG_LOG

/// 开发阶段调试日志。
///
/// 打开「我的 → 调试日志上传」后，App 的运行日志会按小批量实时上传到服务端，
/// 服务端保存到 iOS 项目目录下的 `debug-logs/`（已加入 `.gitignore`，不推送 GitHub）。
/// 网络异常时日志先留在本机，恢复后自动补传。
///
/// 注意：这是当前开发阶段临时功能，正式版本发布前需要整体移除：
/// 1) 删除本文件；
/// 2) 删除 ProfileTabView 里的「调试日志上传」开关；
/// 3) 删除各处的 `DebugLog.info/warn/error` 调用；
/// 4) 删除服务端 `/api/debug/logs` 接口。
final class DebugLog {
    static let shared = DebugLog()
    static let enabledKey = "fs_debugLogUpload"

    private static let deviceIDKey = "fs_debugLogDeviceID"
    private static let maxPending = 4000
    private static let batchSize = 200
    private static let maxMessageLength = 4000

    private let queue = DispatchQueue(label: "fishspot.debuglog.state")
    private let isoFormatter = ISO8601DateFormatter()
    private let deviceID: String
    private let sessionID = UUID().uuidString

    // 以下状态只在 queue 上读写
    private var enabled: Bool
    private var pending: [[String: Any]] = []
    private var flushing = false
    private var flushScheduled = false
    private var flushGeneration = 0
    private var persistScheduled = false
    private var retryDelay: TimeInterval = 2

    private init() {
        // 开发阶段默认开启：只有用户明确关掉过才按 false 处理
        if let saved = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool {
            enabled = saved
        } else {
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            enabled = true
        }
        if let saved = UserDefaults.standard.string(forKey: Self.deviceIDKey), !saved.isEmpty {
            deviceID = saved
        } else {
            let made = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            UserDefaults.standard.set(made, forKey: Self.deviceIDKey)
            deviceID = made
        }
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        loadPersisted()
    }

    /// 开关当前是否开启（未设置过时按开发阶段默认值 true）
    static var isEnabledNow: Bool {
        (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? true
    }

    /// App 启动时调用：如果上次开着开关，继续收集并补传历史待发日志。
    func bootstrap() {
        guard Self.isEnabledNow else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.enabled = true
            self.appendLocked(level: "info", msg: "App 启动 \(Self.appVersionText())")
        }
    }

    /// 开关变化：立即生效并持久化
    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        queue.async { [weak self] in
            guard let self else { return }
            guard self.enabled != on else { return }
            self.enabled = on
            if on {
                self.retryDelay = 2
                self.appendLocked(level: "info", msg: "调试日志上传已开启 \(Self.appVersionText())")
            } else {
                self.cancelScheduledFlushLocked()
                self.persistLocked()
            }
        }
    }

    /// 进后台前调用：马上把待发队列写盘，并尝试立即上传一批，减少被杀进程丢日志的概率
    func flushNow() {
        guard Self.isEnabledNow else { return }
        queue.async { [weak self] in
            guard let self, self.enabled else { return }
            self.persistLocked()
            self.scheduleFlushLocked(delay: 0)
        }
    }

    // MARK: - 对外日志接口

    static func info(_ message: String) { shared.log("info", message) }
    static func warn(_ message: String) { shared.log("warn", message) }
    static func error(_ message: String) { shared.log("error", message) }

    func log(_ level: String, _ message: String) {
        // 开关关闭时连字符串都尽量不做，避免影响正常性能
        guard Self.isEnabledNow else { return }
        queue.async { [weak self] in
            guard let self, self.enabled else { return }
            self.appendLocked(level: level, msg: message)
        }
    }

    // MARK: - 内部队列（仅在 queue 上调用）

    private func appendLocked(level: String, msg: String) {
        let trimmed = msg.count > Self.maxMessageLength
            ? String(msg.prefix(Self.maxMessageLength)) + "…"
            : msg
        let entry: [String: Any] = [
            "id": UUID().uuidString,
            "ts": isoFormatter.string(from: Date()),
            "level": level,
            "msg": trimmed,
        ]
        pending.append(entry)
        if pending.count > Self.maxPending {
            pending.removeFirst(pending.count - Self.maxPending)
        }
        schedulePersistLocked()
        scheduleFlushLocked(delay: 0.8)
    }

    private func scheduleFlushLocked(delay: TimeInterval) {
        guard enabled, !flushing, !pending.isEmpty, !flushScheduled else { return }
        flushScheduled = true
        let gen = flushGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.flushGeneration == gen else { return }
            self.flushScheduled = false
            self.startFlushLocked()
        }
    }

    private func cancelScheduledFlushLocked() {
        flushScheduled = false
        flushGeneration += 1
    }

    private func startFlushLocked() {
        guard enabled, !flushing, !pending.isEmpty else { return }
        flushing = true
        let batch = Array(pending.prefix(Self.batchSize))
        let ids = batch.compactMap { $0["id"] as? String }
        let payload = buildPayload(entries: batch)
        Task { [weak self] in
            var ok = false
            do {
                try await APIClient.shared.uploadDebugLogs(payload)
                ok = true
            } catch {
                ok = false
            }
            guard let self else { return }
            self.queue.async { [weak self] in
                self?.finishFlushLocked(ok: ok, ids: ids)
            }
        }
    }

    private func finishFlushLocked(ok: Bool, ids: [String]) {
        flushing = false
        if ok {
            let sent = Set(ids)
            pending.removeAll { entry in
                guard let id = entry["id"] as? String else { return true }
                return sent.contains(id)
            }
            retryDelay = 2
            persistLocked()
            if !pending.isEmpty {
                scheduleFlushLocked(delay: 0.3)
            }
        } else {
            retryDelay = min(retryDelay * 1.6, 30)
            persistLocked()
            scheduleFlushLocked(delay: retryDelay)
        }
    }

    private func buildPayload(entries: [[String: Any]]) -> [String: Any] {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let system = "iOS " + ProcessInfo.processInfo.operatingSystemVersionString
        return [
            "device": deviceID,
            "deviceName": ProcessInfo.processInfo.hostName,
            "system": system,
            "appVersion": version,
            "build": build,
            "session": sessionID,
            "entries": entries,
        ]
    }

    // MARK: - 本机待发队列持久化

    private var pendingURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("FishspotDebugLog", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pending.json")
    }

    private func loadPersisted() {
        guard let data = try? Data(contentsOf: pendingURL),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let arr = obj as? [[String: Any]] else { return }
        var loaded: [[String: Any]] = []
        for var entry in arr.suffix(Self.maxPending) {
            if entry["id"] as? String == nil {
                entry["id"] = UUID().uuidString
            }
            loaded.append(entry)
        }
        pending = loaded
    }

    private func schedulePersistLocked() {
        guard !persistScheduled else { return }
        persistScheduled = true
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.persistScheduled = false
            self.persistLocked()
        }
    }

    private func persistLocked() {
        guard let data = try? JSONSerialization.data(withJSONObject: pending) else { return }
        try? data.write(to: pendingURL, options: .atomic)
    }

    private static func appVersionText() -> String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(v)(\(b))"
    }
}

#else

/// 正式版（App Store 构建）不包含调试日志上传能力：所有调用静默无操作。
final class DebugLog {
    static let shared = DebugLog()
    static let enabledKey = "fs_debugLogUpload"
    static var isEnabledNow: Bool { false }

    func bootstrap() {}
    func flushNow() {}
    func setEnabled(_ on: Bool) {}
    func log(_ level: String, _ message: String) {}

    static func info(_ message: String) {}
    static func warn(_ message: String) {}
    static func error(_ message: String) {}
}

#endif
