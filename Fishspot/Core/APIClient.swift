import Foundation

enum APIError: LocalizedError {
    case server(String)
    case network(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .server(let m), .network(let m), .decoding(let m): return m
        }
    }
}

private struct ErrorBody: Decodable {
    let detail: String
}

final class APIClient {
    static let shared = APIClient()

    /// 生产地址；测试时可改成本机/直连域名
    let base = URL(string: "https://fishspot.pheapp.com")!
    var token: String?
    var mediaToken: String?

    private let session: URLSession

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
    }

    func url(_ path: String) -> URL {
        if path.hasPrefix("http") { return URL(string: path) ?? base }
        let p = path.hasPrefix("/") ? path : "/" + path
        return URL(string: base.absoluteString + p) ?? base
    }

    /// /uploads/* 需要签名（t=mediaToken），否则 403
    func mediaURL(_ path: String?) -> URL? {
        guard var p = path, !p.isEmpty else { return nil }
        if p.hasPrefix("http") { return URL(string: p) }
        if let t = mediaToken, p.hasPrefix("/uploads/") {
            p += (p.contains("?") ? "&" : "?") + "t=" + t
        }
        return url(p)
    }

    // MARK: - 基础请求

    /// - Parameter attempts: 仅 GET 会重试；POST/PATCH/DELETE 保持一次，
    ///   避免上传、星标这类非幂等请求被重复提交。
    func send(_ request: URLRequest, attempts: Int = 1) async throws -> Data {
        var req = request
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let t = token {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }

        let canRetry = ((req.httpMethod ?? "GET") == "GET")
        let total = max(1, canRetry ? attempts : 1)
        var lastError: Error = APIError.network("网络异常，请稍后再试")

        for i in 0..<total {
            if i > 0 {
                try? await Task.sleep(nanoseconds: UInt64(600_000_000 * i))
            }
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.network("网络异常，请稍后再试")
                }
                if http.statusCode >= 500 {
                    lastError = APIError.server("服务暂时不可用（\(http.statusCode)）")
                    if i < total - 1 { continue }
                    throw lastError
                }
                if http.statusCode >= 400 {
                    if let body = try? JSONDecoder().decode(ErrorBody.self, from: data) {
                        throw APIError.server(body.detail)
                    }
                    throw APIError.server("请求失败（\(http.statusCode)）")
                }
                return data
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                lastError = APIError.network("网络错误 \(e.code.rawValue)：\(e.localizedDescription)")
                if i == total - 1 { throw lastError }
            } catch let e as APIError {
                throw e
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw APIError.network(error.localizedDescription)
            }
        }
        throw lastError
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decoding("数据解析失败")
        }
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        var comps = URLComponents(url: url(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { comps?.queryItems = query }
        guard let u = comps?.url else { throw APIError.network("地址错误") }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        return try decode(try await send(req, attempts: 3))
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

    // MARK: - 人机验证

    /// 取滑块挑战图。字段类型变化（ttl/tol 由整数变小数等）不该让整块验证失败，
    /// 所以先按模型解，失败再退回 JSONSerialization 只取必需的 id / img。
    func captchaChallenge() async throws -> CaptchaChallenge {
        var req = URLRequest(url: url("/api/auth/challenge"))
        req.httpMethod = "GET"
        let data = try await send(req, attempts: 3)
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

    /// 下发短信验证码：服务端要求先过滑块（captchaPass 一次性），防止被当短信网关刷。
    func sendSMS(phone: String, scene: String, captchaPass: String?) async throws -> SmsSendResponse {
        var req = URLRequest(url: url("/api/auth/sms/send"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "phone": phone,
            "scene": scene,
            "captchaPass": captchaPass ?? "",
        ])
        return try decode(try await send(req))
    }

    // MARK: - 上传（multipart）

    func upload(files: [(name: String, data: Data, mime: String)],
                species: String = "",
                note: String = "") async throws -> UploadResponse {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func line(_ s: String) {
            if let d = s.data(using: .utf8) { body.append(d) }
        }

        for f in files {
            line("--\(boundary)\r\n")
            line("Content-Disposition: form-data; name=\"files\"; filename=\"\(f.name)\"\r\n")
            line("Content-Type: \(f.mime)\r\n\r\n")
            body.append(f.data)
            line("\r\n")
        }
        if !species.isEmpty {
            line("--\(boundary)\r\n")
            line("Content-Disposition: form-data; name=\"species\"\r\n\r\n")
            line(species + "\r\n")
        }
        if !note.isEmpty {
            line("--\(boundary)\r\n")
            line("Content-Disposition: form-data; name=\"note\"\r\n\r\n")
            line(note + "\r\n")
        }
        line("--\(boundary)--\r\n")

        var req = URLRequest(url: url("/api/upload"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 300
        return try decode(try await send(req))
    }
}
