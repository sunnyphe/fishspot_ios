import Foundation

enum APIError: LocalizedError {
    case server(String)
    case network(String)
    case decoding(String)
    /// 401：token 失效或被踢下线（登录接口的「账号或密码错误」不算，走 server）
    case unauthorized(String)
    /// 404：上传会话已被服务端清理、手机号未注册等
    case notFound(String)
    /// 409：上传会话正在处理 / 分片不齐等，属于「等一会儿再试」
    case conflict(String)

    var errorDescription: String? {
        switch self {
        case .server(let m): return m
        case .network(let m): return m
        case .decoding(let m): return m
        case .unauthorized(let m): return m
        case .notFound(let m): return m
        case .conflict(let m): return m
        }
    }
}

private struct ErrorBody: Decodable {
    let detail: String
}

final class APIClient {
    static let shared = APIClient()

    /// 服务地址由构建目标写入 Info.plist：
    /// - 生产版（Fishspot）：https://xiaobaodiaodian.xiaobaodiaoyu.cn
    /// - 测试版（FishspotTest）：https://fishspot.pheapp.com
    let base: URL = {
        let fallback = "https://xiaobaodiaodian.xiaobaodiaoyu.cn"
        let raw = (Bundle.main.object(forInfoDictionaryKey: "FS_API_BASE") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: raw.isEmpty ? fallback : raw) ?? URL(string: fallback)!
    }()
    var token: String?
    var mediaToken: String?

    /// 全局 5xx 退避闸门：服务端不可用时所有请求共享同一段冷却，
    /// 避免队列里多条任务在 502 期间同时猛打造成重试风暴。
    private let backoffLock = NSLock()
    private var serverBackoffUntil = Date.distantPast
    private var serverBackoffStep = 0

    private let session: URLSession
    /// 媒体（图片/视频）单独一条会话：走协议缓存，不用 no-cache，
    /// 文件名是内容哈希，可以放心长缓存。
    private let mediaSession: URLSession
    /// 直传 OSS 的 PUT 会话：大文件上传超时放宽；地址是预签名 URL，不带登录头
    private let uploadSession: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        // 真机首次冷启动时网络栈往往还没就绪：宁可快速失败再重试，
        // 也不要用 waitsForConnectivity 把首屏挂住（旧版本就是这样卡在「正在加载验证」）。
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        session = URLSession(configuration: cfg)

        let mcfg = URLSessionConfiguration.default
        mcfg.waitsForConnectivity = false
        mcfg.timeoutIntervalForRequest = 30
        mcfg.timeoutIntervalForResource = 600
        mcfg.requestCachePolicy = .useProtocolCachePolicy
        mcfg.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                 diskCapacity: 256 * 1024 * 1024,
                                 directory: nil)
        mediaSession = URLSession(configuration: mcfg)

        let ucfg = URLSessionConfiguration.default
        ucfg.waitsForConnectivity = false
        ucfg.timeoutIntervalForRequest = 300
        ucfg.timeoutIntervalForResource = 900
        ucfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        uploadSession = URLSession(configuration: ucfg)
    }

    func url(_ path: String) -> URL {
        if path.hasPrefix("http") { return URL(string: path) ?? base }
        let p = path.hasPrefix("/") ? path : "/" + path
        return URL(string: base.absoluteString + p) ?? base
    }

    /// 把服务端返回的素材 key 规范成 `/uploads/<文件名>`。
    /// 注意：`/api/spots` 里的 `storage_key` / `thumb_key` / `play_key` 是**裸文件名**
    /// （如 `a2c41cef961f77c6_v.jpg`），不带 `/uploads/` 前缀；
    /// 而 `coverUrl` 是带前缀的完整路径。老版本只给带前缀的加签名，
    /// 结果详情页把裸文件名拼成 `https://…/a2c41cef961f77c6_v.jpg` → 404，
    /// 这就是「相册封面正常、点进去图片视频全挂」的原因。
    private func uploadsPath(_ raw: String) -> String? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return nil }
        if p.hasPrefix("http") { return p }
        if p.hasPrefix("/uploads/") { return p }
        if p.hasPrefix("/") { return p }
        return "/uploads/" + p
    }

    /// 带签名（t=mediaToken）的素材地址，否则服务端 403
    func mediaURL(_ path: String?) -> URL? {
        guard let raw = path, var p = uploadsPath(raw) else { return nil }
        if p.hasPrefix("http") { return URL(string: p) }
        if p.hasPrefix("/uploads/"), let t = mediaToken {
            p += (p.contains("?") ? "&" : "?") + "t=" + t
        }
        return url(p)
    }

    /// mediaToken 的过期时间（签名格式 `<exp>.<hmac>`），解析失败返回 nil
    var mediaTokenExpiry: Date? {
        guard let t = mediaToken, let head = t.split(separator: ".").first,
              let exp = TimeInterval(head) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// 距过期不足 1 小时就静默续签：mediaToken 有效期 24 小时（服务端 MEDIA_TTL），
    /// App 长期挂在后台再回来时旧签名已失效，表现为所有图片/视频 403。
    @discardableResult
    func ensureFreshMediaToken() async -> Bool {
        if let exp = mediaTokenExpiry, exp.timeIntervalSinceNow > 3600 { return true }
        return await refreshMediaToken()
    }

    /// 重新拉一次 /api/me 换取新的 mediaToken
    @discardableResult
    func refreshMediaToken() async -> Bool {
        guard token != nil else { return false }
        struct Me: Decodable { let mediaToken: String? }
        do {
            let me: Me = try await get("/api/me", attempts: 2, timeout: 10)
            if let mt = me.mediaToken, !mt.isEmpty {
                mediaToken = mt
                return true
            }
        } catch {
            // 网络问题就保持原样，下次再试
        }
        return false
    }

    /// 下载素材字节：403/401 视为签名过期，续签后重试一次。
    /// `onProgress` 回调 0…1；服务端没给 Content-Length 时回调 -1（界面用不确定进度）。
    func mediaData(path: String, attempts: Int = 3,
                   onProgress: ((Double) -> Void)? = nil) async throws -> Data {
        var lastError: Error = APIError.network("素材加载失败")
        for i in 0..<max(1, attempts) {
            // 每轮重算：续签后签名变了，URL 也要跟着变
            guard let url = mediaURL(path) else { throw APIError.server("素材地址无效") }
            do {
                // 不需要进度时走共享的 mediaSession：缩略图会命中 URLCache，
                // 也避免为几十张网格图各建一条 URLSession。
                let data: Data
                let response: URLResponse
                if let onProgress {
                    let (tmp, resp) = try await ProgressDownload.run(url: url, onProgress: onProgress)
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    data = try Data(contentsOf: tmp)
                    response = resp
                } else {
                    let pair = try await mediaSession.data(from: url)
                    data = pair.0
                    response = pair.1
                }
                guard let http = response as? HTTPURLResponse else {
                    return data
                }
                if http.statusCode == 200 {
                    return data
                }
                if http.statusCode == 403 || http.statusCode == 401 {
                    // 签名过期：续签后重试
                    lastError = APIError.server("链接已过期，请重试")
                    let refreshed = await refreshMediaToken()
                    if !refreshed, i == max(1, attempts) - 1 {
                        throw APIError.server("登录状态已失效，请重新登录")
                    }
                } else if http.statusCode == 404 {
                    throw APIError.server("素材不存在（404）")
                } else {
                    lastError = APIError.server("素材加载失败（\(http.statusCode)）")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as APIError {
                throw e
            } catch {
                lastError = APIError.network("网络错误：\(error.localizedDescription)")
                if i < attempts - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(500_000_000 * (i + 1)))
                }
            }
        }
        DebugLog.warn("素材获取失败 path=\(path) err=\(lastError.localizedDescription)")
        throw lastError
    }

    /// 把素材下载到临时文件：视频动辄几十 MB，整段读进内存会顶到内存上限。
    /// 返回的临时文件由调用方负责删除或搬进缓存目录。
    func mediaDownload(path: String,
                       onProgress: ((Double) -> Void)? = nil) async throws -> URL {
        var lastError: Error = APIError.network("素材加载失败")
        for _ in 0..<2 {
            guard let url = mediaURL(path) else { throw APIError.server("素材地址无效") }
            do {
                let (tmp, response) = try await ProgressDownload.run(url: url, onProgress: onProgress)
                guard let http = response as? HTTPURLResponse else { return tmp }
                if http.statusCode == 200 { return tmp }
                try? FileManager.default.removeItem(at: tmp)
                if http.statusCode == 403 || http.statusCode == 401 {
                    // 签名过期：续签后再来一次
                    lastError = APIError.server("链接已过期，请重试")
                    _ = await refreshMediaToken()
                    continue
                }
                lastError = APIError.server("素材下载失败（\(http.statusCode)）")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = APIError.network("网络错误：\(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        DebugLog.warn("素材下载失败 path=\(path) err=\(lastError.localizedDescription)")
        throw lastError
    }

    // MARK: - 全局 5xx 退避

    private func waitForServerGate() async {
        while true {
            backoffLock.lock()
            let until = serverBackoffUntil
            backoffLock.unlock()
            let remain = until.timeIntervalSinceNow
            if remain <= 0 { return }
            let slice = min(remain, 1.0)
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0.02, slice) * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    private func noteServerFailure(_ code: Int) {
        backoffLock.lock()
        serverBackoffStep = min(5, serverBackoffStep + 1)
        let base = min(30.0, 1.5 * pow(2.0, Double(serverBackoffStep - 1)))
        let delay = base + Double.random(in: 0...1.5)
        let until = Date().addingTimeInterval(delay)
        if until > serverBackoffUntil { serverBackoffUntil = until }
        backoffLock.unlock()
        DebugLog.warn("服务端 \(code)，全局退避 \(String(format: "%.1f", delay))s")
    }

    private func noteServerSuccess() {
        backoffLock.lock()
        serverBackoffStep = 0
        serverBackoffUntil = .distantPast
        backoffLock.unlock()
    }

    // MARK: - 基础请求

    /// - Parameter attempts: 默认只有 GET 会重试；POST/PATCH/DELETE 保持一次，
    ///   避免上传、星标这类非幂等请求被重复提交。分片 PUT 是幂等的（服务端按序号覆盖），
    ///   调用方可以显式传 `retryable: true` 让它也重试。
    func send(_ request: URLRequest, attempts: Int = 1, retryable: Bool? = nil) async throws -> Data {
        var req = request
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let t = token {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        let authed = req.value(forHTTPHeaderField: "Authorization") != nil

        let method = req.httpMethod ?? "GET"
        let logPath = req.url?.path ?? ""
        let logEnabled = !logPath.hasPrefix("/api/debug/logs")
        let startedAt = Date()

        let canRetry = retryable ?? (method == "GET")
        let total = max(1, canRetry ? attempts : 1)
        var lastError: Error = APIError.network("网络异常，请稍后再试")

        for i in 0..<total {
            await waitForServerGate()
            if i > 0 {
                let delay = min(20.0, 0.8 * pow(2.0, Double(i - 1))) + Double.random(in: 0...0.6)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.network("网络异常，请稍后再试")
                }
                if http.statusCode >= 500 {
                    // 5xx 归到 network：调用方按「可重试」处理；server 只留给 4xx 的确定性错误
                    lastError = APIError.network("服务暂时不可用（\(http.statusCode)）")
                    noteServerFailure(http.statusCode)
                    if i < total - 1 { continue }
                    if logEnabled {
                        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                        DebugLog.warn("HTTP \(method) \(logPath) -> \(http.statusCode) \(ms)ms \(lastError.localizedDescription)")
                    }
                    throw lastError
                }
                if http.statusCode >= 400 {
                    let err = classify(data, code: http.statusCode, authed: authed)
                    if logEnabled {
                        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                        DebugLog.warn("HTTP \(method) \(logPath) -> \(http.statusCode) \(ms)ms \(err.localizedDescription)")
                    }
                    throw err
                }
                noteServerSuccess()
                if logEnabled {
                    let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                    let code = (http as? HTTPURLResponse)?.statusCode ?? 0
                    DebugLog.info("HTTP \(method) \(logPath) -> \(code) \(ms)ms")
                }
                return data
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                lastError = APIError.network("网络错误 \(e.code.rawValue)：\(e.localizedDescription)")
                if i == total - 1 {
                    if logEnabled { DebugLog.warn("HTTP \(method) \(logPath) 失败：\(lastError.localizedDescription)") }
                    throw lastError
                }
            } catch let e as APIError {
                // 4xx 是确定性结果，重试没意义；5xx 在上面已经自己 continue 过了
                throw e
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let err = APIError.network(error.localizedDescription)
                if logEnabled { DebugLog.warn("HTTP \(method) \(logPath) 失败：\(err.localizedDescription)") }
                throw err
            }
        }
        throw lastError
    }

    /// 把 4xx 的响应体翻成人话，并按语义分类（401 只有「带 token 的请求」才算掉线，
    /// 否则登录页输错密码也会被显示成「登录已过期」）。
    private func classify(_ data: Data, code: Int, authed: Bool) -> APIError {
        let msg = serverMessage(data, code: code)
        switch code {
        case 401 where authed: return .unauthorized(msg)
        case 404: return .notFound(msg)
        case 409: return .conflict(msg)
        default: return .server(msg)
        }
    }

    /// 服务端的 `detail` 可能是字符串，也可能是 `{"message": "...", "missing": [...]}` 这类对象，
    /// 分片接口就用到了后者，不能只按字符串解。
    private func serverMessage(_ data: Data, code: Int) -> String {
        if let body = try? JSONDecoder().decode(ErrorBody.self, from: data), !body.detail.isEmpty {
            return body.detail
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let s = obj["detail"] as? String, !s.isEmpty { return s }
            if let d = obj["detail"] as? [String: Any] {
                if let m = d["message"] as? String, !m.isEmpty {
                    if let missing = d["missing"] as? [Int], !missing.isEmpty {
                        return "\(m)（缺 \(missing.count) 个分片）"
                    }
                    return m
                }
            }
        }
        return "请求失败（\(code)）"
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decoding("数据解析失败")
        }
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [],
                           attempts: Int = 3, timeout: TimeInterval? = nil) async throws -> T {
        var comps = URLComponents(url: url(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { comps?.queryItems = query }
        guard let u = comps?.url else { throw APIError.network("地址错误") }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        if let timeout { req.timeoutInterval = timeout }
        return try decode(try await send(req, attempts: attempts))
    }

    @discardableResult
    func post<T: Decodable>(_ path: String, json: [String: Any] = [:]) async throws -> T {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try decode(try await send(req))
    }

    @discardableResult
    func postNoBody<T: Decodable>(_ path: String) async throws -> T {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        return try decode(try await send(req))
    }

    /// 生成钓点相册的公开分享链接（24 小时有效，兼容旧接口）。
    func createSpotShare(spotId: Int) async throws -> SpotShareLink {
        try await postNoBody("/api/spots/\(spotId)/share")
    }

    /// 创建公开分享：轻量快照 + 素材状态立即返回，不等素材转换/上传。
    /// `spotId` 为 nil 时（非会员本地相册）由 `spot` 快照生成；`media` 按展示顺序传入。
    func createShare(spotId: Int?, spot: [String: Any], media: [[String: Any]]) async throws -> ShareCreateResponse {
        var body: [String: Any] = ["media": media]
        if let spotId, spotId > 0 {
            body["spotId"] = spotId
        } else {
            body["spot"] = spot
        }
        return try await post("/api/shares", json: body)
    }

    /// 分享页占位封面：先上传低清 JPEG，让公开页在素材转换期间显示模糊图。
    func uploadSharePoster(token: String, uid: String, fileURL: URL) async throws {
        let path = "/api/shares/\(token)/media/\(uid)/poster"
        _ = try await uploadMultipart(path: path,
                                      fileField: "file",
                                      fileURL: fileURL,
                                      fileName: "poster.jpg",
                                      mimeType: "image/jpeg",
                                      timeout: 120)
    }

    /// 上传已转好的兼容素材（照片 JPEG / 视频 H.264 MP4）。
    func uploadShareMedia(token: String, uid: String, fileURL: URL, isVideo: Bool) async throws {
        let path = "/api/shares/\(token)/media/\(uid)"
        _ = try await uploadMultipart(path: path,
                                      fileField: "file",
                                      fileURL: fileURL,
                                      fileName: isVideo ? "share.mp4" : "share.jpg",
                                      mimeType: isVideo ? "video/mp4" : "image/jpeg",
                                      timeout: 600)
    }

    /// 会员打开分享：云端直接复制该钓点到自己的相册（服务端负责去重）。
    func importShareCloud(token: String) async throws -> ShareCloudImportResponse {
        try await postNoBody("/api/share/\(token)/import")
    }

    /// 打开分享前读取私有导入数据（含坐标与兼容版素材 key）。
    func getShareImport(token: String) async throws -> ShareImportPayload {
        try await get("/api/share/\(token)/import")
    }

    /// 未登录也能下载分享素材（公开 token 签名 `?s=`），用于非会员本地导入。
    func shareFileDownload(token: String, key: String, attempts: Int = 2,
                           onProgress: ((Double) -> Void)? = nil) async throws -> URL {
        guard let p = uploadsPath(key) else { throw APIError.server("素材地址无效") }
        let full: String
        if p.hasPrefix("http") {
            full = p + (p.contains("?") ? "&" : "?") + "s=" + token
        } else {
            full = p + (p.contains("?") ? "&" : "?") + "s=" + token
        }
        guard let url = URL(string: full, relativeTo: base)?.absoluteURL else {
            throw APIError.network("地址错误")
        }
        var lastError: Error = APIError.network("素材下载失败")
        for i in 0..<max(1, attempts) {
            do {
                let (tmp, response) = try await ProgressDownload.run(url: url, onProgress: onProgress)
                guard let http = response as? HTTPURLResponse else { return tmp }
                if http.statusCode == 200 { return tmp }
                try? FileManager.default.removeItem(at: tmp)
                if http.statusCode == 404 || http.statusCode == 403 {
                    throw APIError.server("分享素材已失效")
                }
                lastError = APIError.server("素材下载失败（\(http.statusCode)）")
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as APIError {
                throw e
            } catch {
                lastError = APIError.network("网络错误：\(error.localizedDescription)")
                if i < attempts - 1 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
        }
        throw lastError
    }

    /// 用临时文件做 multipart body 再走 `upload(fromFile:)`：大视频不整段进内存。
    private func uploadMultipart(path: String, fileField: String, fileURL: URL,
                                 fileName: String, mimeType: String,
                                 timeout: TimeInterval) async throws -> Data {
        let boundary = "----FishspotBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let head = "--\(boundary)\r\n"
            + "Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName)\"\r\n"
            + "Content-Type: \(mimeType)\r\n\r\n"
        let tail = "\r\n--\(boundary)--\r\n"
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-share-body-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: bodyURL) else {
            throw APIError.network("无法创建临时上传文件")
        }
        do {
            try out.write(contentsOf: Data(head.utf8))
            let input = try FileHandle(forReadingFrom: fileURL)
            defer { try? input.close() }
            while true {
                let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
            }
            try out.write(contentsOf: Data(tail.utf8))
            try out.close()
        } catch {
            try? out.close()
            try? FileManager.default.removeItem(at: bodyURL)
            throw APIError.network("读取素材失败：\(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }

        var lastError: Error = APIError.network("上传失败，请稍后再试")
        for i in 0..<3 {
            await waitForServerGate()
            if i > 0 {
                let delay = min(20.0, 0.8 * pow(2.0, Double(i - 1))) + Double.random(in: 0...0.6)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            do {
                let (data, response) = try await session.upload(for: req, fromFile: bodyURL)
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.network("上传响应异常")
                }
                if http.statusCode == 200 {
                    noteServerSuccess()
                    return data
                }
                if http.statusCode >= 500 {
                    lastError = APIError.network("服务暂时不可用（\(http.statusCode)）")
                    noteServerFailure(http.statusCode)
                    continue
                }
                let authed = true
                throw classify(data, code: http.statusCode, authed: authed)
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                lastError = APIError.network("网络错误 \(e.code.rawValue)：\(e.localizedDescription)")
                if i == 2 { throw lastError }
            } catch let e as APIError {
                throw e
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = APIError.network(error.localizedDescription)
                if i == 2 { throw lastError }
            }
        }
        throw lastError
    }

    func patch<T: Decodable>(_ path: String, json: [String: Any]) async throws -> T {
        var req = URLRequest(url: url(path))
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try decode(try await send(req))
    }

    @discardableResult
    func delete<T: Decodable>(_ path: String) async throws -> T {
        var req = URLRequest(url: url(path))
        req.httpMethod = "DELETE"
        return try decode(try await send(req))
    }

    // MARK: - 意见反馈

    struct FeedbackFile {
        let url: URL
        let fileName: String
        let mimeType: String
    }

    private struct FeedbackResponse: Decodable {
        let ok: Bool?
        let id: Int?
    }

    /// 提交意见反馈（multipart：content / contact / files[]）。
    /// 最多 5 个图片或视频附件，逐个流式写入临时请求体，避免大视频整段进内存。
    func submitFeedback(content: String, contact: String, files: [FeedbackFile]) async throws -> Int? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIError.server("请填写意见内容") }
        guard files.count <= 5 else { throw APIError.server("最多添加 5 个图片或视频") }
        let boundary = "----FishspotBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-feedback-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: bodyURL) else {
            throw APIError.network("无法创建临时文件")
        }
        func field(_ name: String, _ value: String) -> String {
            "--\(boundary)\r\n"
                + "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
                + value + "\r\n"
        }
        do {
            try out.write(contentsOf: Data(field("content", trimmed).utf8))
            try out.write(contentsOf: Data(field("contact", contact).utf8))
            for f in files {
                let size = (try? f.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > 100 * 1024 * 1024 {
                    throw APIError.server("单个附件不能超过 100MB")
                }
                let safeName = f.fileName.replacingOccurrences(of: "\"", with: "_")
                let head = "--\(boundary)\r\n"
                    + "Content-Disposition: form-data; name=\"files\"; filename=\"\(safeName)\"\r\n"
                    + "Content-Type: \(f.mimeType)\r\n\r\n"
                try out.write(contentsOf: Data(head.utf8))
                let input = try FileHandle(forReadingFrom: f.url)
                defer { try? input.close() }
                while true {
                    let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    try out.write(contentsOf: chunk)
                }
                try out.write(contentsOf: Data("\r\n".utf8))
            }
            try out.write(contentsOf: Data("--\(boundary)--\r\n".utf8))
            try out.close()
        } catch {
            try? out.close()
            try? FileManager.default.removeItem(at: bodyURL)
            if let e = error as? APIError { throw e }
            throw APIError.network("读取附件失败：\(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        await waitForServerGate()
        var req = URLRequest(url: url("/api/feedback"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 180
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }

        do {
            let (data, response) = try await session.upload(for: req, fromFile: bodyURL)
            guard let http = response as? HTTPURLResponse else {
                throw APIError.network("提交响应异常")
            }
            if http.statusCode >= 500 {
                noteServerFailure(http.statusCode)
                throw APIError.network("服务暂时不可用（\(http.statusCode)）")
            }
            if http.statusCode >= 400 {
                throw classify(data, code: http.statusCode, authed: token != nil)
            }
            noteServerSuccess()
            let resp: FeedbackResponse = try decode(data)
            return resp.id
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError {
            if e.code == .cancelled { throw CancellationError() }
            throw APIError.network("网络错误 \(e.code.rawValue)：\(e.localizedDescription)")
        }
    }

    // MARK: - 开发调试日志（正式版移除）

    /// 把一小批 App 运行日志上传到服务端（保存到 iOS 项目目录 `debug-logs/`）。
    /// 只给 `DebugLog` 调用；请求本身不会再次被记录，避免递归。
    func uploadDebugLogs(_ payload: [String: Any]) async throws {
        var req = URLRequest(url: url("/api/debug/logs"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        req.timeoutInterval = 15
        _ = try await send(req, attempts: 1, retryable: false)
    }

    // MARK: - 人机验证

    /// 取滑块挑战图。字段类型变化（ttl/tol 由整数变小数等）不该让整块验证失败，
    /// 所以先按模型解，失败再退回 JSONSerialization 只取必需的 id / img。
    func captchaChallenge() async throws -> CaptchaChallenge {
        var req = URLRequest(url: url("/api/auth/challenge"))
        req.httpMethod = "GET"
        // 挑战图接口正常几十毫秒；不要再按 15s×3 次把登录页挂住，快速失败让用户点重试
        req.timeoutInterval = 8
        let data = try await send(req, attempts: 1)
        if let c = try? JSONDecoder().decode(CaptchaChallenge.self, from: data) { return c }
        let json = try? JSONSerialization.jsonObject(with: data)
        guard let obj = json as? [String: Any],
              let id = obj["id"] as? String,
              let img = obj["img"] as? String else {
            throw APIError.decoding("验证接口返回格式异常")
        }
        let ttl = (obj["ttl"] as? NSNumber)?.intValue ?? 180
        let tol = (obj["tol"] as? NSNumber)?.doubleValue ?? 28
        return CaptchaChallenge(id: id, img: img, ttl: ttl, tol: tol)
    }

    // MARK: - 短信

    /// 下发短信验证码：新设备需滑块（captchaPass 一次性），已信任设备用 deviceToken 免滑块。
    func sendSMS(phone: String, scene: String, captchaPass: String?,
                 deviceToken: String? = nil) async throws -> SmsSendResponse {
        var req = URLRequest(url: url("/api/auth/sms/send"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "phone": phone,
            "scene": scene,
            "captchaPass": captchaPass ?? "",
        ]
        if let deviceToken, !deviceToken.isEmpty { body["deviceToken"] = deviceToken }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try decode(try await send(req))
    }

    // MARK: - 逆地理（钓点地名）

    /// `/api/geo/reverse` → 钓点基名（区 + 街道）与完整地址。
    ///
    /// 单次尝试：钓点先在本地用日期临时名生成，再异步查服务端地名并改名，
    /// 所以这里不阻塞导入流程，超时可以稍微放宽等待服务端排队。
    func placeInfo(lat: Double, lng: Double, timeout: TimeInterval = 10) async throws -> PlaceInfo {
        var comps = URLComponents(url: url("/api/geo/reverse"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "lat", value: String(lat)),
                             URLQueryItem(name: "lng", value: String(lng))]
        guard let u = comps?.url else { throw APIError.network("地址错误") }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        return try decode(try await send(req, attempts: 1))
    }

    // MARK: - 分片上传 / 断点续传

    /// 打开一个上传会话。服务端按 4MB 切片，返回 `received`（已收到的分片序号）。
    /// 注意：同一个文件重复调 init 会新建一个会话，所以只在本地没有 uploadId 时才调。
    func resumableInit(filename: String, size: Int, species: String, note: String,
                       spotUuid: String = "", mediaUuid: String = "",
                       displayName: String = "", allowNoGps: Bool = false) async throws -> ResumableSession {
        var req = URLRequest(url: url("/api/upload/resumable/init"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "filename": filename, "size": size, "species": species, "note": note,
            // 本地已经建好的钓点 / 已经分配的素材 uuid：服务端沿用，两端就是同一条记录
            "spotUuid": spotUuid, "mediaUuid": mediaUuid,
            // filename 是 uuid.ext，服务端拿它当标题会变成一串 uuid，
            // 所以把相册里的原始文件名单独带过去
            "displayName": displayName,
            // 只有 App 的导入页会给用户「照样导入」这个选项；网页与小程序不带，
            // 服务端照旧拒收无坐标素材
            "allowNoGps": allowNoGps ? 1 : 0,
        ])
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        return try decode(try await send(req, attempts: 2))
    }

    /// 查会话进度：`status` 可能是 uploading / processing / completed，
    /// `received` 就是「服务端已经有的分片」，续传只补差集。
    func resumableStatus(uploadId: String) async throws -> ResumableState {
        var req = URLRequest(url: url("/api/upload/resumable/\(uploadId)"))
        req.httpMethod = "GET"
        return try decode(try await send(req, attempts: 3))
    }

    /// PUT 单个分片。服务端按序号覆盖写，天然幂等，断网重发也不会重叠。
    func resumableChunk(uploadId: String, index: Int, data: Data) async throws -> ResumableAck {
        var req = URLRequest(url: url("/api/upload/resumable/\(uploadId)/chunk/\(index)"))
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 120
        return try decode(try await send(req, attempts: 3, retryable: true))
    }

    private struct DerivativeAck: Decodable {
        let ok: Bool?
        let kind: String?
        let size: Int?
        let complete: Bool?
    }

    /// 上传 App 本机生成好的缩略图/浏览图/封面/720p 播放版（服务器只落盘，不解码不转码）。
    ///
    /// 视频播放版可能几百 MB，不能一次整段 PUT：按 4MB 分片带 offset/total 续传，
    /// 每一片服务端幂等落盘到 `.uploading`，断线重试会从服务端已有位置继续，
    /// 最后一片到达后服务端再校验格式并原子改名为正式文件。
    func resumableDerivative(uploadId: String, kind: String, fileURL: URL,
                             mimeType: String, startOffset: Int = 0,
                             onProgress: ((_ uploaded: Int, _ total: Int) -> Void)? = nil) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let total = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard total > 0 else { throw APIError.server("处理结果为空") }
        let chunkSize = 4 * 1024 * 1024
        var offset = max(0, min(startOffset, total))
        var conflicts = 0

        func putPart(offset: Int, data: Data) async throws -> DerivativeAck? {
            var comps = URLComponents(
                url: self.url("/api/upload/resumable/\(uploadId)/derivative/\(kind)"),
                resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "total", value: String(total)),
            ]
            guard let u = comps?.url else { throw APIError.network("地址错误") }
            var req = URLRequest(url: u)
            req.httpMethod = "PUT"
            req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 120
            req.httpBody = data
            let resp = try await self.send(req, attempts: 3, retryable: true)
            return try? JSONDecoder().decode(DerivativeAck.self, from: resp)
        }

        while true {
            if Task.isCancelled { throw CancellationError() }
            let remaining = total - offset
            let len = min(chunkSize, max(0, remaining))
            let data: Data
            if len > 0 {
                data = try Self.readFileSlice(fileURL, offset: offset, length: len)
            } else {
                data = Data()
            }
            do {
                let ack = try await putPart(offset: offset, data: data)
                let next = offset + len
                if ack?.complete == true || next >= total {
                    onProgress?(total, total)
                    return
                }
                offset = min(total, max(next, ack?.size ?? next))
                onProgress?(offset, total)
            } catch let e as APIError {
                if case .conflict = e {
                    conflicts += 1
                    if conflicts > 5 { throw e }
                    // 服务端临时文件被清理或 offset 不匹配：查状态后按服务端已有进度继续
                    let st = try await resumableStatus(uploadId: uploadId)
                    if st.status != "uploading" { return }
                    if st.derivatives?.contains(kind) == true { return }
                    let serverOffset = st.derivativeSizes?[kind] ?? 0
                    offset = max(0, min(serverOffset, total))
                    continue
                }
                throw e
            }
        }
    }

    private static func readFileSlice(_ url: URL, offset: Int, length: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        let data = try fh.read(upToCount: length) ?? Data()
        guard data.count == length else {
            throw APIError.network("读取处理结果失败，请重试")
        }
        return data
    }

    /// 合并分片并入库：原片与衍生文件都由 App 本机处理完成，服务端只合并、落盘、入库。
    func resumableComplete(uploadId: String, meta: MediaDerivatives.Meta? = nil,
                           rotation: Int = 0, flip: Int = 0) async throws -> ResumableDone {
        var req = URLRequest(url: url("/api/upload/resumable/\(uploadId)/complete"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        if let meta {
            var body: [String: Any] = [
                "clientProcessed": true,
                "shotAt": meta.shotAt,
                "duration": meta.duration,
                "pxW": meta.pxW,
                "pxH": meta.pxH,
                "rotation": rotation,
                "flip": flip,
            ]
            if let lat = meta.lat, let lng = meta.lng {
                body["lat"] = lat
                body["lng"] = lng
            }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try decode(try await send(req, attempts: 2))
    }

    // MARK: - 直传 OSS（生产环境）

    private var directUploadCache: Bool?

    /// 当前服务端是否启用 OSS 直传（/api/config）。只在成功时缓存，失败下次再试。
    func directUploadEnabled() async -> Bool {
        if let cached = directUploadCache { return cached }
        struct Config: Decodable { let directUpload: Bool? }
        do {
            let cfg: Config = try await get("/api/config", attempts: 1, timeout: 8)
            let on = cfg.directUpload ?? false
            if cfg.directUpload != nil { directUploadCache = on }
            return on
        } catch {
            return false
        }
    }

    /// 打开 OSS 直传会话（服务端生成对象 key 与 OSS multipart uploadId）
    func directInit(filename: String, size: Int, species: String, note: String,
                    spotUuid: String = "", mediaUuid: String = "",
                    displayName: String = "", allowNoGps: Bool = false) async throws -> DirectSession {
        var req = URLRequest(url: url("/api/upload/direct/init"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "filename": filename, "size": size, "species": species, "note": note,
            "spotUuid": spotUuid, "mediaUuid": mediaUuid,
            "displayName": displayName, "allowNoGps": allowNoGps ? 1 : 0,
        ])
        return try decode(try await send(req, attempts: 1))
    }

    /// 查直传会话状态：已完成的分片序号（0 起始）、已上传的衍生文件类型
    func directStatus(uploadId: String) async throws -> DirectState {
        var req = URLRequest(url: url("/api/upload/direct/\(uploadId)"))
        req.httpMethod = "GET"
        return try decode(try await send(req, attempts: 3))
    }

    func directPartURL(uploadId: String, index: Int) async throws -> DirectPutURL {
        var req = URLRequest(url: url("/api/upload/direct/\(uploadId)/part/\(index)"))
        req.httpMethod = "GET"
        return try decode(try await send(req, attempts: 2))
    }

    func directDerivativeURL(uploadId: String, kind: String) async throws -> DirectPutURL {
        var req = URLRequest(url: url("/api/upload/direct/\(uploadId)/derivative/\(kind)"))
        req.httpMethod = "GET"
        return try decode(try await send(req, attempts: 2))
    }

    /// 把字节直接 PUT 到 OSS 预签名地址。Content-Type 参与衍生文件的签名，必须一致。
    private func putDirect(urlString: String, data: Data?, fileURL: URL?,
                           contentType: String?) async throws {
        guard let u = URL(string: urlString) else { throw APIError.network("直传地址无效") }
        var req = URLRequest(url: u)
        req.httpMethod = "PUT"
        req.timeoutInterval = 300
        // 分片直传不带 Content-Type（签名未包含该头，随便加会导致 SignatureDoesNotMatch）；
        // 衍生文件的 Content-Type 参与签名，必须用服务端返回的值。
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let respData: Data
        let response: URLResponse
        do {
            if let fileURL {
                let (d, r) = try await uploadSession.upload(for: req, fromFile: fileURL)
                respData = d
                response = r
            } else {
                req.httpBody = data ?? Data()
                let (d, r) = try await uploadSession.data(for: req)
                respData = d
                response = r
            }
        } catch let e as URLError {
            if e.code == .cancelled { throw CancellationError() }
            throw APIError.network("直传失败：\(e.localizedDescription)")
        } catch is CancellationError {
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network("存储服务无响应")
        }
        if (200..<300).contains(http.statusCode) { return }
        let body = String(data: respData.prefix(200), encoding: .utf8) ?? ""
        DebugLog.warn("OSS PUT 失败 status=\(http.statusCode) body=\(body)")
        throw APIError.network("直传失败（\(http.statusCode)）")
    }

    /// 上传一个原片分片到 OSS：每次尝试都取新的预签名地址（过期/断网自动续签重试）
    func directUploadPart(uploadId: String, index: Int, data: Data) async throws {
        var last: APIError = APIError.network("直传失败")
        for attempt in 0..<3 {
            if Task.isCancelled { throw CancellationError() }
            let info = try await directPartURL(uploadId: uploadId, index: index)
            do {
                try await putDirect(urlString: info.url, data: data, fileURL: nil, contentType: nil)
                return
            } catch let e as APIError {
                last = e
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: UInt64(500_000_000 * (attempt + 1)))
            }
        }
        throw last
    }

    /// 上传本机生成的衍生文件到 OSS（单 PUT，从文件流式发送避免整段进内存）
    func directUploadDerivative(uploadId: String, kind: String, fileURL: URL,
                                mimeType: String) async throws {
        var last: APIError = APIError.network("直传失败")
        for attempt in 0..<3 {
            if Task.isCancelled { throw CancellationError() }
            let info = try await directDerivativeURL(uploadId: uploadId, kind: kind)
            do {
                try await putDirect(urlString: info.url, data: nil, fileURL: fileURL,
                                    contentType: info.contentType ?? mimeType)
                return
            } catch let e as APIError {
                last = e
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: UInt64(600_000_000 * (attempt + 1)))
            }
        }
        throw last
    }

    /// 通知服务端合并 OSS 分片、校验衍生文件并入库（元数据与断点续传一致）
    func directComplete(uploadId: String, meta: MediaDerivatives.Meta? = nil,
                        rotation: Int = 0, flip: Int = 0) async throws -> DirectDone {
        var req = URLRequest(url: url("/api/upload/direct/\(uploadId)/complete"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        if let meta {
            var body: [String: Any] = [
                "clientProcessed": true,
                "shotAt": meta.shotAt,
                "duration": meta.duration,
                "pxW": meta.pxW,
                "pxH": meta.pxH,
                "rotation": rotation,
                "flip": flip,
            ]
            if let lat = meta.lat, let lng = meta.lng {
                body["lat"] = lat
                body["lng"] = lng
            }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try decode(try await send(req, attempts: 1))
    }
}

/// 带进度的下载器。
///
/// `URLSession.data(for:)` 拿不到中间进度，`URLSession.bytes(for:)` 又是逐字节交给上层，
/// 大视频走它反而更慢。这里用 `URLSessionDownloadTask` + delegate：字节由系统写临时文件，
/// 只把 `totalBytesWritten / totalBytesExpectedToWrite` 回报给界面。
private final class ProgressDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: ((Double) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession?
    private var cancelled = false
    private var finished = false

    init(onProgress: ((Double) -> Void)?) {
        self.onProgress = onProgress
    }

    static func run(url: URL,
                    onProgress: ((Double) -> Void)?) async throws -> (URL, URLResponse) {
        let download = ProgressDownload(onProgress: onProgress)
        return try await withTaskCancellationHandler {
            try await download.start(url: url)
        } onCancel: {
            download.cancel()
        }
    }

    private func start(url: URL) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if cancelled {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            continuation = cont
            lock.unlock()

            let cfg = URLSessionConfiguration.default
            cfg.waitsForConnectivity = false
            cfg.timeoutIntervalForRequest = 60
            cfg.timeoutIntervalForResource = 900
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            queue.name = "fishspot.media-download"

            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
            lock.lock()
            session = s
            lock.unlock()
            s.downloadTask(with: url).resume()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let s = session
        lock.unlock()
        s?.invalidateAndCancel()
        resume(.failure(CancellationError()))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else {
            onProgress?(-1)
            return
        }
        onProgress?(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // location 在这个回调返回后就会被系统删掉，必须先搬走
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: dst)
        } catch {
            resume(.failure(error))
            return
        }
        guard let response = downloadTask.response else {
            try? FileManager.default.removeItem(at: dst)
            resume(.failure(APIError.network("下载响应为空")))
            return
        }
        // 取消已经先一步恢复 continuation 时，这个临时文件没人接手，得自己删
        if !resume(.success((dst, response))) {
            try? FileManager.default.removeItem(at: dst)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error else { return }   // 成功路径已经在 didFinish 里恢复
        if (error as NSError).code == NSURLErrorCancelled {
            resume(.failure(CancellationError()))
        } else {
            resume(.failure(error))
        }
    }

    /// 只恢复一次：取消与完成可能同时到达。返回 true 表示这次的结果真正交给了调用方。
    @discardableResult
    private func resume(_ result: Result<(URL, URLResponse), Error>) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            return false
        }
        finished = true
        let cont = continuation
        continuation = nil
        let s = session
        session = nil
        lock.unlock()

        s?.finishTasksAndInvalidate()
        cont?.resume(with: result)
        return true
    }
}
