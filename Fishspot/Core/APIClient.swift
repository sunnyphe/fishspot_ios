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
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = true
        session = URLSession(configuration: cfg)
    }

    func url(_ path: String) -> URL {
        URL(string: path, relativeTo: base) ?? base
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

    func send(_ request: URLRequest) async throws -> Data {
        var req = request
        if let t = token {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw APIError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network("网络异常，请稍后再试")
        }
        if http.statusCode >= 400 {
            if let body = try? JSONDecoder().decode(ErrorBody.self, from: data) {
                throw APIError.server(body.detail)
            }
            throw APIError.server("请求失败（\(http.statusCode)）")
        }
        return data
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
        return try decode(try await send(req))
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
