import Combine
import Foundation

/// 下载任务中心：把「原图 / 原片 / 视频 720p」这些下载也纳入同步队列。
///
/// 上传任务有自己的持久化队列（`UploadManager`），下载是一次性的、不必断点续传，
/// 所以这里只保存在内存里；页面关掉后任务继续跑，跑完留一条记录供「同步队列」展示。
@MainActor
final class TransferCenter: ObservableObject {
    static let shared = TransferCenter()

    struct DownloadTask: Identifiable, Equatable {
        enum Status: Equatable {
            case downloading
            case ok
            case failed
        }

        let id: UUID
        var title: String
        /// 「原图」「原片」「视频 720p」
        var detail: String
        var progress: Double
        var status: Status
        var message: String

        var statusText: String {
            switch status {
            case .downloading:
                if progress < 0 { return "下载中" }
                return "\(Int((progress * 100).rounded()))%"
            case .ok: return "完成"
            case .failed: return "失败"
            }
        }
    }

    @Published private(set) var downloads: [DownloadTask] = []

    /// 已完成的下载只留最近这些条，避免页面越积越长
    private let maxFinished = 20

    private init() {}

    var activeCount: Int { downloads.filter { $0.status == .downloading }.count }
    var finishedCount: Int { downloads.filter { $0.status != .downloading }.count }

    func begin(title: String, detail: String) -> UUID {
        let task = DownloadTask(id: UUID(), title: title, detail: detail,
                                progress: -1, status: .downloading, message: "")
        downloads.insert(task, at: 0)
        trimFinished()
        return task.id
    }

    func update(_ id: UUID, progress: Double) {
        guard let i = downloads.firstIndex(where: { $0.id == id }),
              downloads[i].status == .downloading else { return }
        downloads[i].progress = min(1, max(-1, progress))
    }

    func finish(_ id: UUID, error: String? = nil) {
        guard let i = downloads.firstIndex(where: { $0.id == id }) else { return }
        if let error {
            downloads[i].status = .failed
            downloads[i].message = error
        } else {
            downloads[i].status = .ok
            downloads[i].progress = 1
        }
        trimFinished()
    }

    func cancel(_ id: UUID) {
        downloads.removeAll { $0.id == id }
    }

    func clearFinished() {
        downloads.removeAll { $0.status != .downloading }
    }

    private func trimFinished() {
        let finished = downloads.indices.filter { downloads[$0].status != .downloading }
        guard finished.count > maxFinished else { return }
        for i in finished.dropFirst(maxFinished).reversed() {
            downloads.remove(at: i)
        }
    }
}
