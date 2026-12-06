import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 上传队列的唯一持有者。
///
/// 设计要点（对齐网页端 `uploadResumableOne`）：
/// 1. **任务先落盘再上传**：选中的素材被搬进沙盒并写入任务清单，
///    所以关掉弹窗、退到后台、甚至划掉 App 都不会丢任务；
/// 2. **续传靠服务端会话**：任务记住 `uploadId` 与已收到的分片序号，
///    重新进入 App 时只补差集，不会从头再传一遍 200MB 的视频；
/// 3. **串行 + 自动退避**：一次只传一条，网络抖动时指数退避重试，
///    连续失败就停在「待续传」，回到前台或手动点「继续上传」接着来。
@MainActor
final class UploadManager: ObservableObject {
    static let shared = UploadManager()

    /// 与服务端 `RESUME_CHUNK_SIZE` 对齐前的兜底值（init 会返回真实值）
    static let fallbackChunkSize = 4 * 1024 * 1024
    static let maxAttempts = 6
    static let allowedExts: Set<String> = ["jpg", "jpeg", "png", "heic", "webp", "mp4", "mov", "m4v"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v"]

    @Published private(set) var tasks: [UploadTask] = []
    @Published private(set) var running = false
    @Published private(set) var accountId: Int?

    /// 一批任务排队跑完且有成功项时回调，用来刷新相册 + 提示
    var onBatchDone: ((Int) -> Void)?

    private let store = UploadStore.shared
    private var worker: Task<Void, Never>?
    private var pauseRequested = false
    private var appActive = true
    /// 队列是「卡住」停下的（断网/掉登录）还是「干完了」停下的：
    /// 卡住时不能自动重启，否则会变成无间隔重试
    private var stalled = false
    private var batchOK = 0

    var pending: [UploadTask] { tasks.filter { $0.isPending } }
    var pendingCount: Int { pending.count }
    var finishedCount: Int { tasks.filter { $0.isFinished }.count }

    var overallProgress: Double {
        let list = pending
        guard !list.isEmpty else { return 0 }
        let sum = list.reduce(0.0) { $0 + ($1.status == .queued ? 0 : max(0.02, $1.progress)) }
        return min(1, sum / Double(list.count))
    }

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
        var loaded = store.pruneFinished(store.load(accountId: acc))
        for i in loaded.indices where loaded[i].isPending {
            // 上次是被杀进程掐断的（状态停在 uploading/processing），
            // 真实进度以服务端会话为准，这里先标成待续传。
            if loaded[i].status == .uploading || loaded[i].status == .processing {
                loaded[i].status = .waiting
                loaded[i].message = "上次没传完，接着传…"
            }
        }
        tasks = loaded
        store.save(tasks, accountId: acc)
        store.vacuum(accountId: acc, keeping: tasks)
        if !pending.isEmpty { start() }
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
        var changed = false
        for i in tasks.indices where tasks[i].isPending && tasks[i].status == .uploading {
            tasks[i].status = .waiting
            tasks[i].message = "上次中断，正在续传…"
            changed = true
        }
        if changed { persist() }
        pauseRequested = false
        start()
    }

    /// 退出登录：停掉队列（任务与素材保留，同账号再登录时还能续）
    func suspend() {
        pauseRequested = true
        worker?.cancel()
        worker = nil
        running = false
        endBackgroundAssertion()
        tasks = []
        accountId = nil
    }

    // MARK: - 入队

    /// 把选中的素材变成持久化任务，并立即开始上传
    @discardableResult
    func enqueue(_ picks: [PickedMedia], species: String, note: String) -> [String] {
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
                spotUuid: pick.spotUuid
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
        }
        persist()
        start()
        return ids
    }

    /// 某个钓点里还在排队的素材数：导入即建点后，相册卡片要显示「N 项待上传」
    func pendingCount(forSpot uuid: String) -> Int {
        guard !uuid.isEmpty else { return 0 }
        return tasks.filter { $0.spotUuid == uuid && $0.isPending }.count
    }

    /// 手动「继续上传 / 全部重试」
    func retryAll() {
        guard accountId != nil else { return }
        for i in tasks.indices where tasks[i].isPending && tasks[i].status == .waiting {
            tasks[i].message = ""
        }
        persist()
        pauseRequested = false
        start()
    }

    /// 删除某条任务（连本地素材一起删）
    func cancel(_ id: String) {
        guard let t = tasks.first(where: { $0.id == id }) else { return }
        store.removePayload(t)
        tasks.removeAll { $0.id == id }
        persist()
    }

    func clearFinished() {
        guard tasks.contains(where: { $0.isFinished }) else { return }
        tasks.removeAll { $0.isFinished }
        persist()
    }

    // MARK: - 队列

    private func start() {
        guard accountId != nil, worker == nil else { return }
        guard tasks.contains(where: { $0.isPending }) else {
            running = false
            return
        }
        pauseRequested = false
        stalled = false
        running = true
        beginBackgroundAssertion()
        worker = Task { [weak self] in
            await self?.drain()
            self?.finish()
        }
    }

    private func drain() async {
        while !pauseRequested {
            guard let next = tasks.first(where: { $0.isPending }) else { return }
            let canContinue = await runOne(next.id)
            if !canContinue {
                stalled = true
                return
            }
        }
    }

    private func finish() {
        worker = nil
        running = false
        endBackgroundAssertion()
        if batchOK > 0 {
            let n = batchOK
            batchOK = 0
            onBatchDone?(n)
        }
        persist()
        if stalled {
            stalled = false
            return
        }
        // 干完一轮时又来了新任务（enqueue 撞上收尾）→ 接着跑，别让任务卡在等待
        if !pauseRequested && tasks.contains(where: { $0.isPending }) {
            start()
        }
    }

    /// 跑一条任务；返回 false 表示「现在不适合继续下一条了」（暂停/断网/掉登录）
    private func runOne(_ id: String) async -> Bool {
        for attempt in 1...Self.maxAttempts {
            if pauseRequested || !appActive {
                markWaiting(id, "已暂停，回到 App 后自动续传")
                return false
            }
            mutate(id) { t in
                t.status = .uploading
                t.attempts += 1
                t.message = attempt > 1 ? "第 \(attempt) 次尝试…" : ""
            }
            do {
                let result = try await transfer(id)
                apply(result, id)
                // 没有结果（服务端没回话）也算一次未完成，不能立刻重来
                if tasks.first(where: { $0.id == id })?.isPending == true { return false }
                return true
            } catch let f as Failure {
                switch f {
                case .inactive:
                    markWaiting(id, "已暂停，回到 App 后自动续传")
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
                    if let t = tasks.first(where: { $0.id == id }) { store.removePayload(t) }
                    persist()
                    return true
                case .retryable(let m):
                    guard attempt < Self.maxAttempts else {
                        markWaiting(id, "\(m)；网络恢复后回到 App 会自动继续，也可以点「继续上传」")
                        return false
                    }
                    let delay = min(20.0, pow(1.7, Double(attempt)))
                    markWaiting(id, "\(m)，\(Int(delay)) 秒后重试…")
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            } catch is CancellationError {
                markWaiting(id, "已暂停，回到 App 后自动续传")
                return false
            } catch {
                markWaiting(id, error.localizedDescription)
                return false
            }
        }
        return false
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

        // 本地钓点必须先落到服务端：否则 init 时服务端找不到它，会按坐标另建一个
        if let spotUuid = snap.spotUuid, !spotUuid.isEmpty {
            let synced = await SyncService.shared.ensureSpotSynced(uuid: spotUuid)
            if !synced { throw Failure.retryable("钓点信息还没同步上去，稍后自动继续") }
        }

        var uploadId = snap.uploadId
        var chunkSize = snap.chunkSize > 0 ? snap.chunkSize : Self.fallbackChunkSize
        var total = snap.totalChunks
        var received = Set(snap.received)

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
                } else {
                    chunkSize = st.chunkSize
                    total = st.totalChunks
                    received = Set(st.received ?? [])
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
                spotUuid: snap.spotUuid ?? "", mediaUuid: mediaUuid ?? ""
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

        // 4) 让服务端合并 + 抽 GPS + 生成缩略图/转码
        mutate(id) { t in
            t.status = .processing
            t.progress = 0.98
            t.message = "服务器正在合并分片…"
        }
        persist()
        do {
            let done = try await APIClient.shared.resumableComplete(uploadId: session)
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
                t.message = "服务器正在处理…"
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
        if let t = tasks.first(where: { $0.id == id }) { store.removePayload(t) }
        if finishedOK { batchOK += 1 }
        persist()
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
