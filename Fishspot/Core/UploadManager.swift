import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Darwin)
import Darwin
#endif
#if canImport(os)
import os
#endif

/// 上传队列的唯一持有者。
///
/// 设计要点（对齐网页端 `uploadResumableOne`）：
/// 1. **任务先落盘再上传**：选中的素材被搬进沙盒并写入任务清单，
///    所以关掉弹窗、退到后台、甚至划掉 App 都不会丢任务；
/// 2. **续传靠服务端会话**：任务记住 `uploadId` 与已收到的分片序号，
///    重新进入 App 时只补差集，不会从头再传一遍 200MB 的视频；
/// 3. **多路并发 + 失败隔离**：会员队列最多同时传 3 条；单条失败只让它自己
///    等待退避，不阻塞其他素材。退避次数用尽后停在该条的「待续传」，
///    回到前台或手动点「继续上传」会重新排队。
@MainActor
final class UploadManager: ObservableObject {
    static let shared = UploadManager()

    /// 与服务端 `RESUME_CHUNK_SIZE` 对齐前的兜底值（init 会返回真实值）
    static let fallbackChunkSize = 4 * 1024 * 1024
    static let maxAttempts = 6
    /// 动态并发上限：实际并发按 CPU / 内存占用在 1…maxConcurrent 之间实时调整
    static let maxConcurrent = 8
    static let allowedExts: Set<String> = ["jpg", "jpeg", "png", "heic", "webp", "mp4", "mov", "m4v"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v"]

    @Published private(set) var tasks: [UploadTask] = []
    @Published private(set) var running = false
    @Published private(set) var accountId: Int?

    /// 一批任务排队跑完且有成功项时回调，用来刷新相册 + 提示
    var onBatchDone: ((Int) -> Void)?
    /// 本机队列的素材有变化（入队、封面图生成好、上传完成）时回调：
    /// 相册要立刻把「还在传的素材」显示出来，不能等下一次服务端同步
    var onLocalChange: (() -> Void)?

    private let store = UploadStore.shared
    private var workers: [Task<Void, Never>] = []
    private var workerCount = 0
    private var workerGeneration = 0
    private var activeIDs: Set<String> = []
    /// 单条任务失败后的下一次自动重试时间（只在本会话内存中）
    private var retryAfter: [String: Date] = [:]
    /// 自动重试次数耗尽的任务：不再自动挑中，等用户「继续上传」或回到前台
    private var parked: Set<String> = []
    private var pauseRequested = false
    private var appActive = true
    private var batchOK = 0

    // MARK: 资源自适应的并发控制
    /// 当前允许的 worker 上限（随 CPU / 内存采样调整）
    private var desiredWorkers = 1
    private var adaptiveTarget = 3
    private var monitorTask: Task<Void, Never>?
    private var memLimitBytes: Double = 0
    private var baseFootprintBytes: Double = 0
    private var lastCPUTime: Double = 0
    private var lastSampleDate = Date()

    var pending: [UploadTask] { tasks.filter { $0.isPending } }
    var pendingCount: Int { pending.count }
    var finishedCount: Int { tasks.filter { $0.isFinished }.count }
    /// 未完成任务占用的本机原片体积（「本地缓存」页展示）
    var pendingBytes: Int64 {
        pending.reduce(0) { $0 + Int64(max(0, $1.size)) }
    }

    var overallProgress: Double {
        let list = pending
        guard !list.isEmpty else { return 0 }
        let sum = list.reduce(0.0) { $0 + ($1.status == .queued ? 0 : max(0.02, $1.progress)) }
        return min(1, sum / Double(list.count))
    }

    /// 队列是否有进行中/待处理任务（「我的」页面同步队列只显示一个小点）
    var hasActiveTasks: Bool { hasWork() || !activeIDs.isEmpty }

    /// 相册顶栏的小红点：有未完成任务时显示数量
    var badgeText: String? {
        let n = pendingCount
        guard n > 0 else { return nil }
        return n > 9 ? "9+" : "\(n)"
    }

    // MARK: - 生命周期

    /// App 启动 / 登录成功后调用：读磁盘上的任务清单并自动续传
    func activate(accountId: Int?) {
        self.accountId = accountId
        guard let acc = accountId else {
            tasks = []
            return
        }
        activeIDs.removeAll()
        retryAfter.removeAll()
        parked.removeAll()
        var loaded = store.pruneFinished(store.load(accountId: acc))
        for i in loaded.indices where loaded[i].isPending {
            // 上次是被杀进程掐断的（状态停在 uploading/processing），
            // 真实进度以服务端会话为准，这里先标成待续传。
            loaded[i].attempts = 0
            if loaded[i].status == .uploading || loaded[i].status == .processing {
                loaded[i].status = .waiting
                loaded[i].message = "上次没传完，接着传…"
            }
        }
        tasks = loaded
        store.save(tasks, accountId: acc)
        store.vacuum(accountId: acc, keeping: tasks)
        MediaDerivatives.prune(keeping: Set(tasks.filter { $0.isPending }.map { $0.id }))
        // 本机缓存只留压缩版：超了按最久没用删（封面/720p 都在这一个目录里）
        Task.detached(priority: .utility) { LocalPreview.enforceQuota() }
        // 上次没来得及生成封面的（例如刚导入就被杀掉），这次补上
        for t in tasks where t.isPending { preparePoster(t.id) }
        notifyLocalChange()
        if !pending.isEmpty {
            if SyncService.shared.canBackupToCloud {
                start()
            } else if SyncService.shared.accessMode == .readOnly {
                pauseForNoCloudBackup()
            }
        }
    }

    /// 退到后台：让当前分片传完就停，剩下的下次回前台/下次启动继续
    func pauseForBackground() {
        appActive = false
        pauseRequested = true
    }

    /// 回到前台：把中断的任务重新排上队
    func resumeFromBackground() {
        appActive = true
        guard accountId != nil else { return }
        guard SyncService.shared.canBackupToCloud else { return }
        retryAfter.removeAll()
        parked.removeAll()
        var changed = false
        for i in tasks.indices where tasks[i].isPending {
            if tasks[i].status == .uploading {
                tasks[i].status = .waiting
                tasks[i].message = "上次中断，正在续传…"
                changed = true
            }
            if tasks[i].attempts > 0 { tasks[i].attempts = 0 }
        }
        if changed { persist() }
        pauseRequested = false
        start()
    }

    /// 会员到期/不再续费：立即停止云端备份，保留未完成任务与本地原片，
    /// 续费后点「继续上传」从断点接着传。
    func pauseForNoCloudBackup() {
        pauseRequested = true
        workerGeneration += 1
        for w in workers { w.cancel() }
        workers.removeAll()
        workerCount = 0
        activeIDs.removeAll()
        retryAfter.removeAll()
        parked.removeAll()
        running = false
        stopResourceMonitor()
        endBackgroundAssertion()
        var changed = false
        for i in tasks.indices where tasks[i].isPending {
            if tasks[i].status == .uploading || tasks[i].status == .processing {
                tasks[i].status = .waiting
                changed = true
            }
            let msg = "会员已到期，云端备份已暂停；续费后可继续上传"
            if tasks[i].message != msg {
                tasks[i].message = msg
                changed = true
            }
        }
        if changed { persist() }
        notifyLocalChange()
    }

    /// 退出登录：停掉队列（任务与素材保留，同账号再登录时还能续）
    func suspend() {
        pauseRequested = true
        workerGeneration += 1
        for w in workers { w.cancel() }
        workers.removeAll()
        workerCount = 0
        activeIDs.removeAll()
        retryAfter.removeAll()
        parked.removeAll()
        running = false
        stopResourceMonitor()
        endBackgroundAssertion()
        tasks = []
        accountId = nil
    }

    // MARK: - 入队

    /// 把选中的素材变成持久化任务，并立即开始上传（非会员/会员到期仅下载时直接本地入库）
    @discardableResult
    func enqueue(_ picks: [PickedMedia], species: String, note: String) -> [String] {
        if !SyncService.shared.canBackupToCloud {
            return enqueueLocal(picks)
        }
        guard let acc = accountId else { return [] }
        var ids: [String] = []
        for pick in picks {
            let id = UUID().uuidString
            let ext = pick.ext.lowercased()
            let isVideo = pick.isVideo || Self.videoExts.contains(ext)
            let limit = (isVideo ? 500 : 50) * 1024 * 1024
            var task = UploadTask.make(
                id: id, name: "\(id).\(ext)", displayName: pick.displayName,
                ext: ext, size: pick.size, mime: pick.mime, isVideo: isVideo,
                species: species, note: note, accountId: acc,
                // 导入时已经按 GPS 在本地归好类；没定位的就留空，交给服务端按坐标处理
                spotUuid: pick.spotUuid, shotAt: pick.shotAt,
                mediaUuid: pick.mediaUuid ?? "",
                // 用户确认过「照样导入」：服务端才允许收这条没坐标的素材
                allowNoGps: pick.noGps,
                lat: pick.lat, lng: pick.lng,
                sourceAssetId: pick.sourceAssetId
            )

            if !Self.allowedExts.contains(ext) {
                task.status = .failed
                task.progress = 1
                task.message = ext.isEmpty ? "无法识别文件格式" : "不支持的格式（.\(ext)）"
                try? FileManager.default.removeItem(at: pick.url)
            } else if pick.size > limit {
                task.status = .failed
                task.progress = 1
                task.message = "超过 \(limit / 1024 / 1024)MB，服务端不收这么大的文件"
                try? FileManager.default.removeItem(at: pick.url)
            } else {
                do {
                    let size = try store.adopt(source: pick.url, taskID: id, ext: ext)
                    if size <= 0 {
                        task.status = .failed
                        task.progress = 1
                        task.message = "读取到的文件是空的"
                        store.removePayload(task)
                    } else {
                        task.size = size
                    }
                } catch {
                    task.status = .failed
                    task.progress = 1
                    task.message = "素材读取失败：\(error.localizedDescription)"
                }
            }

            tasks.append(task)
            ids.append(id)
            if task.isPending { preparePoster(id) }
        }
        persist()
        notifyLocalChange()
        start()
        return ids
    }

    /// 非会员本地导入：原片直接搬进 OriginalStore，素材写进本地快照，
    /// 不创建上传任务、不请求服务器。钓点由调用方提前 resolve/建好。
    private func enqueueLocal(_ picks: [PickedMedia]) -> [String] {
        var ids: [String] = []
        var added: [(mediaUuid: String, url: URL, isVideo: Bool)] = []
        for var pick in picks {
            pick.ensureMediaUuid()
            guard let mediaUuid = pick.mediaUuid else { continue }
            let ext = pick.ext.lowercased()
            let isVideo = pick.isVideo || Self.videoExts.contains(ext)
            let limit = (isVideo ? 500 : 50) * 1024 * 1024
            guard Self.allowedExts.contains(ext), pick.size > 0, pick.size <= limit,
                  let spotUuid = pick.spotUuid, !spotUuid.isEmpty else {
                try? FileManager.default.removeItem(at: pick.url)
                continue
            }
            guard let stored = OriginalStore.adoptLocal(source: pick.url, mediaUuid: mediaUuid,
                                                        ext: ext, isVideo: isVideo) else {
                try? FileManager.default.removeItem(at: pick.url)
                continue
            }
            let attrs = try? FileManager.default.attributesOfItem(atPath: stored.path)
            let finalSize = (attrs?[.size] as? NSNumber)?.intValue ?? pick.size
            guard finalSize > 0 else {
                try? FileManager.default.removeItem(at: stored)
                continue
            }
            _ = SyncService.shared.addLocalMedia(
                spotUuid: spotUuid, mediaUuid: mediaUuid,
                kind: isVideo ? "video" : "photo", title: pick.displayName,
                shotAt: pick.shotAt, lat: pick.lat, lng: pick.lng)
            added.append((mediaUuid, stored, isVideo))
            ids.append(UUID().uuidString)
        }
        if !added.isEmpty {
            // 先把素材挂进相册（立即可见），封面在后台生成后补一次刷新
            notifyLocalChange()
            for item in added {
                Task { [weak self] in
                    guard await LocalPreview.makePoster(mediaUuid: item.mediaUuid,
                                                        fileURL: item.url,
                                                        isVideo: item.isVideo) != nil else { return }
                    self?.notifyPosterProgress()
                }
            }
        }
        return ids
    }

    // MARK: - 本机素材（上传完成前也要能看、能播）

    /// 某个钓点里还没落到服务端的素材：相册与详情页立刻显示它们
    func localMedia(forSpot uuid: String) -> [LocalTaskMedia] {
        guard !uuid.isEmpty else { return [] }
        return tasks.compactMap { t in
            guard t.spotUuid == uuid, let mediaUuid = t.mediaUuid, !mediaUuid.isEmpty else { return nil }
            // duplicate = 服务端早有同一条原片，它已经在那张相册里了，本地不该再重复显示
            guard t.status != .duplicate, t.status != .failed else { return nil }
            let file = store.payloadURL(t)
            let exists = FileManager.default.fileExists(atPath: file.path)
            return LocalTaskMedia(
                uuid: mediaUuid,
                isVideo: t.isVideo,
                title: t.displayName,
                shotAt: t.shotAt,
                createdAt: t.createdAt,
                fileURL: exists ? file : nil,
                posterPath: LocalPreview.existingPoster(mediaUuid: mediaUuid),
                status: t.status,
                progress: t.progress,
                rotation: t.rotation,
                flip: t.flip
            )
        }
    }

    /// 队列里还没上传完的素材调整显示方向：落盘后会随 complete 元数据一起上报
    func setLocalOrientation(mediaUuid: String, rotation: Int, flip: Int) {
        guard !mediaUuid.isEmpty, let i = tasks.firstIndex(where: { $0.mediaUuid == mediaUuid }) else { return }
        tasks[i].rotation = MediaTransform.normalize(rotation)
        tasks[i].flip = flip != 0 ? 1 : 0
        tasks[i].updatedAt = Date()
        persist()
        notifyLocalChange()
    }

    /// 某条素材在队列里的原片（只在本机文件确实存在时返回）
    func localFileURL(forMedia uuid: String) -> URL? {
        guard let t = tasks.first(where: { $0.mediaUuid == uuid }) else { return nil }
        let url = store.payloadURL(t)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 某条素材的队列状态文案；服务端已有该素材时返回 nil。
    /// `includeFinished` 只给「本地独有、服务端还没这条」的素材用：
    /// 它刚传完但增量还没拉下来，得说明「已上传，正在同步」，不能当成还在排队。
    func localNote(forMedia uuid: String, includeFinished: Bool = false) -> (text: String, progress: Double)? {
        guard let t = tasks.first(where: { $0.mediaUuid == uuid }),
              t.status != .duplicate, t.status != .failed else { return nil }
        switch t.status {
        case .queued:
            return ("排队等待上传", 0)
        case .uploading:
            return ("正在上传 \(Int((t.progress * 100).rounded()))%", t.progress)
        case .waiting:
            return ("待续传（回到 App 自动继续）", t.progress)
        case .processing:
            return ("正在处理素材…", max(t.progress, 0.01))
        case .ok:
            return includeFinished ? ("已上传，正在同步", 1) : nil
        default:
            return nil
        }
    }

    /// 生成封面图：照片降采样、视频抽首帧。做完通知界面刷新，
    /// 这样「刚才还是一块灰格子」的相册封面会在一两秒内自己长出图。
    private func preparePoster(_ id: String) {
        guard let t = tasks.first(where: { $0.id == id }),
              let mediaUuid = t.mediaUuid, !mediaUuid.isEmpty else { return }
        let isVideo = t.isVideo
        let url = store.payloadURL(t)
        Task { [weak self] in
            guard await LocalPreview.makePoster(mediaUuid: mediaUuid, fileURL: url, isVideo: isVideo) != nil
            else { return }
            self?.notifyPosterProgress()
        }
    }

    private var posterNotifyScheduled = false

    /// 批量生成封面时合并刷新，避免 170 条素材触发 170 次相册重算
    private func notifyPosterProgress() {
        if posterNotifyScheduled { return }
        posterNotifyScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.posterNotifyScheduled = false
            self?.notifyLocalChange()
        }
    }

    private func notifyLocalChange() {
        onLocalChange?()
    }

    /// 某个钓点里还在排队的素材数：导入即建点后，相册卡片要显示「N 项待上传」
    func pendingCount(forSpot uuid: String) -> Int {
        guard !uuid.isEmpty else { return 0 }
        return tasks.filter { $0.spotUuid == uuid && $0.isPending }.count
    }

    /// 手动「继续上传 / 全部重试」
    func retryAll() {
        guard accountId != nil else { return }
        guard SyncService.shared.canBackupToCloud else {
            if SyncService.shared.accessMode == .readOnly { pauseForNoCloudBackup() }
            return
        }
        retryAfter.removeAll()
        parked.removeAll()
        for i in tasks.indices where tasks[i].isPending {
            tasks[i].attempts = 0
            if tasks[i].status == .waiting { tasks[i].message = "" }
        }
        persist()
        pauseRequested = false
        start()
    }

    /// 删除某条任务（连本地素材一起删）
    func cancel(_ id: String) {
        guard let t = tasks.first(where: { $0.id == id }) else { return }
        store.removePayload(t)
        MediaDerivatives.remove(taskID: id)
        if let mediaUuid = t.mediaUuid {
            LocalPreview.removePoster(mediaUuid: mediaUuid)
        }
        tasks.removeAll { $0.id == id }
        persist()
        notifyLocalChange()
    }

    /// 相册被删除：把它还没传完的任务一并取消（原片与封面一起清掉）。
    /// 不取消的话，队列会继续把素材传上去，服务端按 spotUuid 又把钓点建回来。
    func cancelPending(forSpot uuid: String) {
        guard !uuid.isEmpty else { return }
        let ids = tasks.filter { $0.spotUuid == uuid && $0.isPending }.map { $0.id }
        for id in ids { cancel(id) }
    }

    func clearFinished() {
        guard tasks.contains(where: { $0.isFinished }) else { return }
        tasks.removeAll { $0.isFinished }
        persist()
        notifyLocalChange()
    }

    // MARK: - 队列

    private func start() {
        // 非会员/会员到期不往云端传任何素材
        guard SyncService.shared.canBackupToCloud else {
            running = false
            return
        }
        guard accountId != nil else { return }
        guard hasWork() else {
            if workerCount == 0 { running = false }
            return
        }
        pauseRequested = false
        if !running {
            running = true
            beginBackgroundAssertion()
            startResourceMonitor()
        }
        updateWorkers()
    }

    /// 按当前待传数量与资源预算创建 / 结束 worker（worker 会在当前任务完成后自行退出多余的部分）
    private func updateWorkers() {
        guard running, !pauseRequested, hasWork() else { return }
        let workCount = tasks.filter { $0.isPending && !parked.contains($0.id) }.count
        let cap = min(Self.maxConcurrent, max(1, workCount))
        desiredWorkers = max(1, min(cap, adaptiveTarget))
        while workerCount < desiredWorkers {
            workerCount += 1
            let gen = workerGeneration
            let task = Task { @MainActor [weak self] in
                let retired = await self?.workerLoop() ?? false
                self?.workerExited(gen, retiredByShrink: retired)
            }
            workers.append(task)
        }
    }

    // MARK: - 资源监控（CPU / 内存）

    private func startResourceMonitor() {
        guard monitorTask == nil else { return }
        sampleResourceBaseline()
        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.running, self.appActive, !self.pauseRequested else { continue }
                self.sampleAndAdjustConcurrency()
            }
        }
    }

    private func stopResourceMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func sampleResourceBaseline() {
        let footprint = Self.processFootprintBytes()
        let available = Double(os_proc_available_memory())
        if available > 0 {
            memLimitBytes = footprint + available
        } else {
            memLimitBytes = Double(ProcessInfo.processInfo.physicalMemory) * 0.5
        }
        baseFootprintBytes = footprint
        lastCPUTime = Self.processCPUTimeSeconds()
        lastSampleDate = Date()
        adaptiveTarget = min(3, Self.maxConcurrent)
    }

    /// 每秒采样一次：
    /// - 队列（整个 App 的增量占用）不超过 App 可用资源的 50%
    /// - App 当前总占用不超过 App 可用资源的 80%
    /// 超过就降并发，明显低于阈值就逐步升到最大并发。
    private func sampleAndAdjustConcurrency() {
        let now = Date()
        let dt = now.timeIntervalSince(lastSampleDate)
        let cpuTime = Self.processCPUTimeSeconds()
        let footprint = Self.processFootprintBytes()
        if memLimitBytes <= 0 || memLimitBytes < footprint {
            let available = Double(os_proc_available_memory())
            memLimitBytes = available > 0 ? footprint + available
                : Double(ProcessInfo.processInfo.physicalMemory) * 0.5
            baseFootprintBytes = min(baseFootprintBytes, footprint)
        }
        let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        let cpuRatio = dt > 0 ? max(0, cpuTime - lastCPUTime) / (dt * cores) : 0
        lastCPUTime = cpuTime
        lastSampleDate = now
        guard memLimitBytes > 0 else { return }
        let totalMemRatio = footprint / memLimitBytes
        let queueMemRatio = max(0, footprint - baseFootprintBytes) / memLimitBytes
        // CPU 采样比较敏感，做一点平滑避免一帧抖动就缩容
        let smoothedCPU = cpuRatio * 0.7 + lastSmoothedCPU * 0.3
        lastSmoothedCPU = smoothedCPU

        let totalOver = totalMemRatio > 0.78 || smoothedCPU > 0.78
        let queueOver = queueMemRatio > 0.46 || smoothedCPU > 0.48
        var next = adaptiveTarget
        if totalOver || queueOver {
            next = max(1, next - 1)
        } else if totalMemRatio < 0.55 && queueMemRatio < 0.28 && smoothedCPU < 0.32 {
            next = min(Self.maxConcurrent, next + 1)
        }
        if next != adaptiveTarget {
            adaptiveTarget = next
            DebugLog.info("上传并发调整 -> \(adaptiveTarget) cpu=\(String(format: "%.2f", smoothedCPU)) mem=\(String(format: "%.2f", totalMemRatio)) queueMem=\(String(format: "%.2f", queueMemRatio))")
        }
        updateWorkers()
    }

    private var lastSmoothedCPU: Double = 0

    private static func processFootprintBytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint)
    }

    private static func processCPUTimeSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000
    }

    /// 是否还有值得自动跑的待传任务（未完成且未被停在「待续传」）
    private func hasWork() -> Bool {
        tasks.contains { $0.isPending && !parked.contains($0.id) }
    }

    /// 挑一条现在就可以开传的任务：跳过正在传的、已停的、还没到重试时间的。
    private func pickNextTask() -> String? {
        let now = Date()
        for t in tasks where t.isPending {
            if activeIDs.contains(t.id) || parked.contains(t.id) { continue }
            if let due = retryAfter[t.id], due > now { continue }
            return t.id
        }
        return nil
    }

    private func nextRetryDate() -> Date? {
        var earliest: Date?
        for t in tasks where t.isPending {
            if activeIDs.contains(t.id) || parked.contains(t.id) { continue }
            guard let due = retryAfter[t.id] else { continue }
            if earliest == nil || due < earliest! { earliest = due }
        }
        return earliest
    }

    /// 一个上传 worker：并发数由资源监控实时控制，多余 worker 在本次任务完成后退出。
    /// 返回 true 表示已因缩容自行退出（workerCount 已在这里扣减）。
    private func workerLoop() async -> Bool {
        while !pauseRequested && appActive {
            if workerCount > desiredWorkers {
                workerCount = max(0, workerCount - 1)
                return true
            }
            if let id = pickNextTask() {
                activeIDs.insert(id)
                retryAfter.removeValue(forKey: id)
                let keepGoing = await runOneAttempt(id)
                activeIDs.remove(id)
                if !keepGoing && (pauseRequested || !appActive) { break }
                continue
            }
            if let next = nextRetryDate() {
                // 等最近一个退避到期的任务；分段睡以便 enqueue/前台恢复能及时响应
                let wait = min(0.4, max(0.05, next.timeIntervalSinceNow))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            break
        }
        return false
    }

    private func workerExited(_ gen: Int, retiredByShrink: Bool) {
        guard gen == workerGeneration else { return }
        if !retiredByShrink { workerCount = max(0, workerCount - 1) }
        if workerCount == 0 { finish() }
    }

    private func finish() {
        workers.removeAll()
        workerCount = 0
        running = false
        stopResourceMonitor()
        endBackgroundAssertion()
        if batchOK > 0 {
            let n = batchOK
            batchOK = 0
            onBatchDone?(n)
        }
        persist()
        // 干完一轮时又来了新任务（enqueue 撞上收尾）→ 接着跑，别让任务卡在等待
        if !pauseRequested && appActive && hasWork() {
            start()
        }
    }

    /// 跑一条任务的一次尝试。返回 false 表示「全局暂停/掉登录，先不继续」；
    /// 单条失败只安排它自己的退避，其他任务继续上传，绝不卡住整个队列。
    private func runOneAttempt(_ id: String) async -> Bool {
        guard let task = tasks.first(where: { $0.id == id }), task.isPending else { return true }
        if pauseRequested || !appActive {
            markWaiting(id, "已暂停，回到 App 后自动续传")
            return false
        }
        let attempt = task.attempts + 1
        mutate(id) { t in
            t.status = .uploading
            t.attempts = attempt
            t.message = attempt > 1 ? "第 \(attempt) 次尝试…" : ""
        }
        persist()
        do {
            let result = try await transfer(id)
            apply(result, id)
            // 没有结果（服务端没回话）也算一次未完成，稍后按退避重试
            if tasks.first(where: { $0.id == id })?.isPending == true {
                scheduleRetry(id, message: "服务端没给结果，稍后自动重试", attempt: attempt)
            }
            return true
        } catch let f as Failure {
            switch f {
            case .inactive:
                if tasks.first(where: { $0.id == id })?.isPending == true {
                    markWaiting(id, "已暂停，回到 App 后自动续传")
                }
                return false
            case .unauthorized(let m):
                markWaiting(id, m.isEmpty ? "登录已过期，请重新登录" : m)
                pauseRequested = true
                return false
            case .fatal(let m):
                mutate(id) { t in
                    t.status = .failed
                    t.progress = 1
                    t.message = m
                }
                if let t = tasks.first(where: { $0.id == id }) {
                    store.removePayload(t)
                    MediaDerivatives.remove(taskID: id)
                }
                persist()
                notifyLocalChange()
                return true
            case .retryable(let m):
                if attempt < Self.maxAttempts {
                    let delay = Self.retryDelay(attempt)
                    scheduleRetry(id, message: "\(m)，\(Int(delay.rounded())) 秒后重试…",
                                  attempt: attempt, delay: delay)
                } else {
                    parked.insert(id)
                    retryAfter.removeValue(forKey: id)
                    markWaiting(id, "\(m)；已暂停自动重试，可点「继续上传」")
                }
                return true
            }
        } catch is CancellationError {
            if tasks.first(where: { $0.id == id })?.isPending == true {
                markWaiting(id, "已暂停，回到 App 后自动续传")
            }
            return false
        } catch {
            if attempt < Self.maxAttempts {
                let delay = Self.retryDelay(attempt)
                scheduleRetry(id, message: "\(error.localizedDescription)，\(Int(delay.rounded())) 秒后重试…",
                              attempt: attempt, delay: delay)
            } else {
                parked.insert(id)
                retryAfter.removeValue(forKey: id)
                markWaiting(id, "\(error.localizedDescription)；已暂停自动重试，可点「继续上传」")
            }
            return true
        }
    }

    /// 退避时间加随机抖动，避免多条任务在同一时刻齐刷刷重试
    private static func retryDelay(_ attempt: Int) -> TimeInterval {
        let base = min(25.0, pow(1.7, Double(attempt)))
        return base + Double.random(in: 0...min(3.0, base * 0.35))
    }

    private func scheduleRetry(_ id: String, message: String, attempt: Int, delay: TimeInterval? = nil) {
        let d = delay ?? Self.retryDelay(attempt)
        retryAfter[id] = Date().addingTimeInterval(d)
        markWaiting(id, message)
    }

    private enum Failure: Error {
        case retryable(String)
        case fatal(String)
        case unauthorized(String)
        case inactive
    }

    // MARK: - 单条传输

    private func transfer(_ id: String) async throws -> UploadResult? {
        do {
            return try await transferInner(id)
        } catch let f as Failure {
            throw f
        } catch let e as APIError {
            switch e {
            case .unauthorized(let m):
                throw Failure.unauthorized(m)
            case .server(let m):
                // 4xx 是确定性失败（格式不支持、文件超限…），重试没意义
                throw Failure.fatal(m)
            default:
                throw Failure.retryable(e.localizedDescription)
            }
        } catch is CancellationError {
            throw Failure.inactive
        } catch {
            throw Failure.retryable(error.localizedDescription)
        }
    }

    private func transferInner(_ id: String) async throws -> UploadResult? {
        guard let snap = tasks.first(where: { $0.id == id }) else { throw Failure.fatal("任务已被删除") }
        let fileURL = store.payloadURL(snap)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw Failure.fatal("本地素材已丢失，请重新选择这个文件")
        }

        // 老任务可能还没有本地素材 uuid，这里补一个并落盘，之后续传都用同一个
        var mediaUuid = snap.mediaUuid
        if mediaUuid == nil {
            let made = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            mediaUuid = made
            mutate(id) { $0.mediaUuid = made }
            persist()
        }

        // 本地先处理素材：照片生成 thumb(640)/view(1920) JPEG，视频生成封面(720)与 720p H.264/AAC MP4。
        // 服务端只合并原片 + 落盘衍生文件 + 入库，不再用 Pillow/ffmpeg 处理大素材。
        if !MediaDerivatives.isPrepared(taskID: id, isVideo: snap.isVideo) {
            mutate(id) { t in
                t.status = .processing
                t.progress = max(t.progress, 0.01)
                t.message = "正在本机处理素材…"
            }
            notifyLocalChange()
            persist()
            let prepared = try await MediaDerivatives.prepare(
                taskID: id, isVideo: snap.isVideo, sourceURL: fileURL,
                lat: snap.lat, lng: snap.lng, shotAt: snap.shotAt)
            mutate(id) { t in
                t.lat = prepared.meta.lat
                t.lng = prepared.meta.lng
                t.status = .uploading
                t.message = ""
            }
            persist()
            if pauseRequested || !appActive { throw Failure.inactive }
        }

        // 本地钓点必须先落到服务端：否则 init 时服务端找不到它，会按坐标另建一个
        if let spotUuid = snap.spotUuid, !spotUuid.isEmpty {
            let synced = await SyncService.shared.ensureSpotSynced(uuid: spotUuid)
            if !synced { throw Failure.retryable("钓点信息还没同步上去，稍后自动继续") }
        }

        // 生产环境启用 OSS 时：原片与衍生文件由 App 用预签名 URL 直接上传到 OSS，
        // ECS 只负责会话签发、校验与入库；测试环境或旧会话继续走 ECS 分片上传。
        let useDirect: Bool
        if snap.uploadId != nil {
            useDirect = snap.directUpload ?? false
        } else {
            useDirect = await APIClient.shared.directUploadEnabled()
        }
        if useDirect {
            return try await transferDirect(id, snap: snap, fileURL: fileURL, mediaUuid: mediaUuid ?? "")
        }

        var uploadId = snap.uploadId
        var chunkSize = snap.chunkSize > 0 ? snap.chunkSize : Self.fallbackChunkSize
        var total = snap.totalChunks
        var received = Set(snap.received)
        var uploadedDerivatives = Set<String>()
        var derivativeBytes: [String: Int] = [:]

        // 1) 有会话就先问服务端：完成了吗？传到第几片了？
        if let exist = uploadId {
            do {
                let st = try await APIClient.shared.resumableStatus(uploadId: exist)
                if st.status == "completed" { return st.result }
                if st.status == "processing" {
                    if let r = try await waitProcessing(exist) { return r }
                    let again = try await APIClient.shared.resumableStatus(uploadId: exist)
                    if again.status == "completed" { return again.result }
                    chunkSize = again.chunkSize
                    total = again.totalChunks
                    received = Set(again.received ?? [])
                    uploadedDerivatives = Set(again.derivatives ?? [])
                    derivativeBytes = again.derivativeSizes ?? [:]
                } else {
                    chunkSize = st.chunkSize
                    total = st.totalChunks
                    received = Set(st.received ?? [])
                    uploadedDerivatives = Set(st.derivatives ?? [])
                    derivativeBytes = st.derivativeSizes ?? [:]
                }
            } catch let e as APIError {
                if case .notFound = e {
                    uploadId = nil       // 服务端已清理这个会话（7 天），重新开局
                } else {
                    throw e
                }
            }
        }

        // 2) 没有会话就开一个
        if uploadId == nil {
            let s = try await APIClient.shared.resumableInit(
                filename: snap.name, size: snap.size, species: snap.species, note: snap.note,
                spotUuid: snap.spotUuid ?? "", mediaUuid: mediaUuid ?? "",
                // 服务端拿这个当素材标题，所以必须是相册里的原始文件名
                displayName: snap.displayName,
                allowNoGps: snap.allowNoGps ?? false
            )
            uploadId = s.uploadId
            chunkSize = s.chunkSize
            total = s.totalChunks
            received = []
            mutate(id) { t in
                t.uploadId = s.uploadId
                t.chunkSize = s.chunkSize
                t.totalChunks = s.totalChunks
                t.received = []
                t.progress = max(t.progress, 0.01)
            }
            persist()
        }

        guard let session = uploadId, total > 0, chunkSize > 0 else {
            throw Failure.fatal("服务端返回的上传会话异常")
        }

        // 3) 只补没传到的分片
        for index in 0..<total {
            if received.contains(index) { continue }
            // 任务可能已被用户取消（例如整个相册被删）：别把剩下的分片继续传上去。
            // 返回 nil 让 drain 直接去跑下一条，而不是把整个队列判成「卡住」
            if !tasks.contains(where: { $0.id == id }) { return nil }
            if pauseRequested { throw Failure.inactive }
            let start = index * chunkSize
            let end = min(snap.size, start + chunkSize)
            let data = try readChunk(fileURL, offset: start, length: end - start)
            do {
                _ = try await APIClient.shared.resumableChunk(uploadId: session, index: index, data: data)
            } catch let e as APIError {
                if case .conflict = e {
                    let st = try await APIClient.shared.resumableStatus(uploadId: session)
                    if st.status == "completed" { return st.result }
                    if st.status == "processing" { return try await waitProcessing(session) }
                    throw Failure.retryable("分片对齐中，马上继续")
                }
                throw e
            }
            received.insert(index)
            mutate(id) { t in
                t.received = received.sorted()
                t.totalChunks = total
                t.chunkSize = chunkSize
                t.progress = min(0.97, Double(received.count) / Double(total) * 0.97)
                t.message = ""
            }
            persist()
        }

        // 4) 上传本机生成好的衍生文件（缩略图/浏览图/视频封面/720p 播放版）
        if !tasks.contains(where: { $0.id == id }) { return nil }
        let cur = tasks.first(where: { $0.id == id }) ?? snap
        let prepared = try await MediaDerivatives.prepare(
            taskID: id, isVideo: snap.isVideo, sourceURL: fileURL,
            lat: cur.lat, lng: cur.lng, shotAt: cur.shotAt)
        let partsToSend = prepared.files.filter { !uploadedDerivatives.contains($0.kind) }
        for (partIndex, part) in partsToSend.enumerated() {
            if !tasks.contains(where: { $0.id == id }) { return nil }
            if pauseRequested { throw Failure.inactive }
            let partSize = ((try? FileManager.default.attributesOfItem(atPath: part.url.path))?[.size] as? NSNumber)?.intValue ?? 0
            let startAt = derivativeBytes[part.kind] ?? 0
            mutate(id) { t in
                t.status = .uploading
                t.progress = max(t.progress, 0.97 + Double(partIndex) / Double(max(1, partsToSend.count)) * 0.009)
                t.message = "正在上传处理结果（\(partIndex + 1)/\(partsToSend.count)）…"
            }
            persist()
            do {
                try await APIClient.shared.resumableDerivative(
                    uploadId: session, kind: part.kind, fileURL: part.url, mimeType: part.mime,
                    startOffset: startAt)
            } catch let e as APIError {
                if case .conflict = e {
                    let st = try await APIClient.shared.resumableStatus(uploadId: session)
                    if st.status == "completed" { return st.result }
                    if st.status == "processing" { return try await waitProcessing(session) }
                    throw Failure.retryable("上传状态同步中，马上继续")
                }
                throw e
            }
            uploadedDerivatives.insert(part.kind)
            derivativeBytes[part.kind] = partSize
            mutate(id) { t in
                t.progress = max(t.progress, 0.97 + Double(partIndex + 1) / Double(max(1, partsToSend.count)) * 0.009)
                t.message = ""
            }
            persist()
        }

        // 5) 让服务端合并分片 + 落盘衍生文件 + 入库
        if !tasks.contains(where: { $0.id == id }) { return nil }
        mutate(id) { t in
            t.status = .processing
            t.progress = 0.98
            t.message = "正在完成入库…"
        }
        persist()
        do {
            let done = try await APIClient.shared.resumableComplete(
                uploadId: session, meta: prepared.meta,
                rotation: tasks.first(where: { $0.id == id })?.rotation ?? 0,
                flip: tasks.first(where: { $0.id == id })?.flip ?? 0)
            if done.status == "completed" { return done.result }
            guard let r = try await waitProcessing(session) else {
                throw Failure.retryable("服务器还在处理，稍后自动继续")
            }
            return r
        } catch let e as APIError {
            if case .conflict(let m) = e {
                let st = try await APIClient.shared.resumableStatus(uploadId: session)
                if st.status == "completed" { return st.result }
                if st.status == "processing" { return try await waitProcessing(session) }
                throw Failure.retryable(m.isEmpty ? "还有分片没传齐，正在补传" : m)
            }
            throw e
        }
    }

    // MARK: - 直传 OSS（生产环境）

    /// 直传流程：状态对齐 → 分片 PUT 到 OSS → 衍生文件 PUT 到 OSS → complete 入库。
    /// 本地任务清单记录 uploadId / received / uploadedDerivatives，杀进程后仍能只补差集。
    private func transferDirect(_ id: String, snap: UploadTask, fileURL: URL,
                                mediaUuid: String) async throws -> UploadResult? {
        var uploadId = snap.uploadId
        var chunkSize = snap.chunkSize > 0 ? snap.chunkSize : Self.fallbackChunkSize
        var total = snap.totalChunks
        var received = Set(snap.received)
        var uploadedDerivatives = Set(snap.uploadedDerivatives ?? [])

        // 1) 已有会话先问服务端进度
        if let exist = uploadId {
            do {
                var st = try await APIClient.shared.directStatus(uploadId: exist)
                if st.status == "completed" { return st.result }
                if st.status == "processing" {
                    if let r = try await waitDirectProcessing(exist) { return r }
                    st = try await APIClient.shared.directStatus(uploadId: exist)
                    if st.status == "completed" { return st.result }
                }
                chunkSize = st.chunkSize
                total = st.totalChunks
                received = Set(st.received ?? [])
                uploadedDerivatives = Set(st.derivatives ?? [])
                mutate(id) { t in
                    t.directUpload = true
                    t.chunkSize = chunkSize
                    t.totalChunks = total
                    t.received = received.sorted()
                    t.uploadedDerivatives = uploadedDerivatives.sorted()
                }
                persist()
            } catch let e as APIError {
                if case .notFound = e {
                    uploadId = nil
                    received = []
                    uploadedDerivatives = []
                    mutate(id) { t in
                        t.uploadId = nil
                        t.received = []
                        t.uploadedDerivatives = []
                    }
                    persist()
                } else {
                    throw e
                }
            }
        }

        // 2) 没有会话就开一个（服务端生成 OSS key + multipart uploadId）
        if uploadId == nil {
            do {
                let s = try await APIClient.shared.directInit(
                    filename: snap.name, size: snap.size, species: snap.species, note: snap.note,
                    spotUuid: snap.spotUuid ?? "", mediaUuid: mediaUuid,
                    displayName: snap.displayName, allowNoGps: snap.allowNoGps ?? false)
                uploadId = s.uploadId
                chunkSize = s.chunkSize
                total = s.totalChunks
                received = []
                uploadedDerivatives = []
                mutate(id) { t in
                    t.directUpload = true
                    t.uploadId = s.uploadId
                    t.chunkSize = s.chunkSize
                    t.totalChunks = s.totalChunks
                    t.received = []
                    t.uploadedDerivatives = []
                    t.progress = max(t.progress, 0.01)
                    t.message = ""
                }
                persist()
            } catch let e as APIError {
                if case .notFound = e {
                    // 服务端清理了旧会话或未部署直传接口：清空旧 uploadId，重新开局
                    mutate(id) { t in
                        t.uploadId = nil
                        t.directUpload = nil
                        t.received = []
                        t.uploadedDerivatives = []
                    }
                    persist()
                }
                throw e
            }
        }

        guard let session = uploadId, total > 0, chunkSize > 0 else {
            throw Failure.fatal("服务端返回的上传会话异常")
        }

        // 3) 只补没传的分片，每一片直接 PUT 到 OSS 预签名地址
        for index in 0..<total {
            if received.contains(index) { continue }
            if !tasks.contains(where: { $0.id == id }) { return nil }
            if pauseRequested { throw Failure.inactive }
            let start = index * chunkSize
            let end = min(snap.size, start + chunkSize)
            let data = try readChunk(fileURL, offset: start, length: end - start)
            do {
                try await APIClient.shared.directUploadPart(uploadId: session, index: index, data: data)
            } catch let e as APIError {
                if case .conflict = e {
                    // 原片已合并完成或服务端状态变化：对齐后继续（衍生文件/完成阶段）
                    let st = try await APIClient.shared.directStatus(uploadId: session)
                    if st.status == "completed" { return st.result }
                    if st.status == "processing" {
                        if let r = try await waitDirectProcessing(session) { return r }
                    }
                    received = Set(st.received ?? [])
                    uploadedDerivatives = Set(st.derivatives ?? [])
                    mutate(id) { t in
                        t.received = received.sorted()
                        t.uploadedDerivatives = uploadedDerivatives.sorted()
                    }
                    persist()
                    if received.contains(index) { continue }
                    throw Failure.retryable("分片状态同步中，马上继续")
                }
                throw e
            }
            received.insert(index)
            mutate(id) { t in
                t.directUpload = true
                t.received = received.sorted()
                t.totalChunks = total
                t.chunkSize = chunkSize
                t.progress = min(0.97, Double(received.count) / Double(total) * 0.97)
                t.message = ""
            }
            persist()
        }

        // 4) 上传本机生成好的衍生文件（缩略图/浏览图/视频封面/720p 播放版）
        if !tasks.contains(where: { $0.id == id }) { return nil }
        let cur = tasks.first(where: { $0.id == id }) ?? snap
        let prepared = try await MediaDerivatives.prepare(
            taskID: id, isVideo: snap.isVideo, sourceURL: fileURL,
            lat: cur.lat, lng: cur.lng, shotAt: cur.shotAt)
        let partsToSend = prepared.files.filter { !uploadedDerivatives.contains($0.kind) }
        for (partIndex, part) in partsToSend.enumerated() {
            if !tasks.contains(where: { $0.id == id }) { return nil }
            if pauseRequested { throw Failure.inactive }
            mutate(id) { t in
                t.status = .uploading
                t.progress = max(t.progress, 0.97 + Double(partIndex) / Double(max(1, partsToSend.count)) * 0.008)
                t.message = "正在上传处理结果（\(partIndex + 1)/\(partsToSend.count)）…"
            }
            persist()
            do {
                try await APIClient.shared.directUploadDerivative(
                    uploadId: session, kind: part.kind, fileURL: part.url, mimeType: part.mime)
            } catch let e as APIError {
                if case .conflict = e {
                    let st = try await APIClient.shared.directStatus(uploadId: session)
                    if st.status == "completed" { return st.result }
                    if st.status == "processing" {
                        if let r = try await waitDirectProcessing(session) { return r }
                    }
                    uploadedDerivatives = Set(st.derivatives ?? [])
                    mutate(id) { t in
                        t.uploadedDerivatives = uploadedDerivatives.sorted()
                    }
                    persist()
                    if uploadedDerivatives.contains(part.kind) { continue }
                    throw Failure.retryable("上传状态同步中，马上继续")
                }
                throw e
            }
            uploadedDerivatives.insert(part.kind)
            mutate(id) { t in
                t.uploadedDerivatives = uploadedDerivatives.sorted()
                t.progress = max(t.progress, 0.97 + Double(partIndex + 1) / Double(max(1, partsToSend.count)) * 0.008)
                t.message = ""
            }
            persist()
        }

        // 5) 通知服务端合并 OSS 分片、校验文件并入库
        if !tasks.contains(where: { $0.id == id }) { return nil }
        mutate(id) { t in
            t.status = .processing
            t.progress = 0.98
            t.message = "正在完成入库…"
        }
        persist()
        let cur2 = tasks.first(where: { $0.id == id }) ?? snap
        do {
            let done = try await APIClient.shared.directComplete(
                uploadId: session, meta: prepared.meta,
                rotation: cur2.rotation ?? 0, flip: cur2.flip ?? 0)
            if done.status == "completed" { return done.result }
            guard let r = try await waitDirectProcessing(session) else {
                throw Failure.retryable("服务器还在处理，稍后自动继续")
            }
            return r
        } catch let e as APIError {
            if case .conflict(let m) = e {
                let st = try await APIClient.shared.directStatus(uploadId: session)
                if st.status == "completed" { return st.result }
                if st.status == "processing" {
                    if let r = try await waitDirectProcessing(session) { return r }
                }
                // 服务端校验失败会回落到 uploading：同步已有进度，下一次只补缺的文件
                mutate(id) { t in
                    t.status = .uploading
                    t.received = st.received ?? []
                    t.uploadedDerivatives = st.derivatives ?? []
                }
                persist()
                throw Failure.retryable(m.isEmpty ? "还有文件没传齐，正在补传" : m)
            }
            throw e
        }
    }

    private func waitDirectProcessing(_ uploadId: String) async throws -> UploadResult? {
        for _ in 0..<90 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if pauseRequested { throw Failure.inactive }
            let st = try await APIClient.shared.directStatus(uploadId: uploadId)
            if st.status == "completed" { return st.result }
            if st.status != "processing" { return nil }
            mutate(uploadId: uploadId) { t in
                t.progress = min(0.99, max(t.progress, 0.98))
                t.message = "正在完成入库…"
            }
        }
        return nil
    }

    /// 服务端合并大文件时，状态会停在 processing；轮询到 completed 或回落成 uploading
    private func waitProcessing(_ uploadId: String) async throws -> UploadResult? {
        for _ in 0..<90 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if pauseRequested { throw Failure.inactive }
            let st = try await APIClient.shared.resumableStatus(uploadId: uploadId)
            if st.status == "completed" { return st.result }
            if st.status != "processing" { return nil }
            mutate(uploadId: uploadId) { t in
                t.progress = min(0.99, max(t.progress, 0.98))
                t.message = "正在完成入库…"
            }
        }
        return nil
    }

    private func readChunk(_ url: URL, offset: Int, length: Int) throws -> Data {
        guard length > 0 else { throw Failure.fatal("本地文件长度与任务记录不一致，请重新选择") }
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        let data = try fh.read(upToCount: length) ?? Data()
        guard data.count == length else {
            throw Failure.fatal("本地文件不完整（应有 \(length) 字节，读到 \(data.count)），请重新选择")
        }
        return data
    }

    private func apply(_ result: UploadResult?, _ id: String) {
        guard let r = result else {
            markWaiting(id, "服务端没给结果，稍后自动重试")
            return
        }
        var finishedOK = false
        mutate(id) { t in
            t.progress = 1
            if r.ok == true {
                t.status = .ok
                t.spotName = r.spotName ?? ""
                t.message = ""
                finishedOK = true
            } else if r.duplicate == true {
                t.status = .duplicate
                t.message = r.error ?? "该素材之前已上传过，已跳过"
            } else {
                t.status = .failed
                t.message = r.error ?? "上传失败"
            }
        }
        if let t = tasks.first(where: { $0.id == id }) {
            // 本地导入的素材就是原图：上传成功后不要把队列里的原片删掉，
            // 移进 OriginalStore，之后详情页直接按原图预览（换设备/重装则没有这份）。
            if r.ok == true || r.duplicate == true {
                OriginalStore.adopt(task: t, payload: store.payloadURL(t))
            } else {
                store.removePayload(t)
            }
        }
        MediaDerivatives.remove(taskID: id)
        if finishedOK { batchOK += 1 }
        persist()
        // 状态变了：相册里这条素材的「待上传 xx%」要立刻更新
        notifyLocalChange()
        // 服务端已经落库：立刻拉一次增量，本地「刚建的钓点 + 新素材」马上对齐
        if finishedOK || (result?.duplicate == true) {
            SyncService.shared.noteUploaded(spotUuid: result?.spotUuid ?? "", mediaUuid: result?.mediaUuid ?? "")
        }
    }

    // MARK: - 小工具

    private func mutate(_ id: String, _ body: (inout UploadTask) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        body(&tasks[i])
        tasks[i].updatedAt = Date()
    }

    private func mutate(uploadId: String, _ body: (inout UploadTask) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.uploadId == uploadId }) else { return }
        body(&tasks[i])
        tasks[i].updatedAt = Date()
    }

    private func markWaiting(_ id: String, _ message: String) {
        mutate(id) { t in
            guard t.isPending else { return }
            t.status = .waiting
            t.message = message
        }
        persist()
    }

    private func persist() {
        guard let acc = accountId else { return }
        store.save(tasks, accountId: acc)
    }

    // MARK: - 后台保活

    #if canImport(UIKit)
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    /// 退到后台后系统只给几十秒：申请一个后台任务，把手上这一片传完；
    /// 时间到就标记暂停，下次启动从断点接着来。
    private func beginBackgroundAssertion() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "fishspot.upload") { [weak self] in
            guard let self else { return }
            self.pauseRequested = true
            self.endBackgroundAssertion()
        }
    }

    private func endBackgroundAssertion() {
        guard bgTask != .invalid else { return }
        let id = bgTask
        bgTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
    #else
    private func beginBackgroundAssertion() {}
    private func endBackgroundAssertion() {}
    #endif
}
