import SwiftUI
import WebKit

enum LegalKind: String, Identifiable {
    case terms
    case privacy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .terms: return "用户协议"
        case .privacy: return "隐私政策"
        }
    }

    var fileName: String { rawValue }
}

struct LegalDoc: Identifiable {
    let id = UUID()
    let kind: LegalKind
    let html: String

    /// 协议正文随 App 打包（与网页版 legal.js 同源），离线也能查看
    static func load(_ kind: LegalKind) -> LegalDoc {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: kind.fileName, withExtension: "html"),
            Bundle.main.url(forResource: kind.fileName, withExtension: "html", subdirectory: "legal"),
            Bundle.main.url(forResource: kind.fileName, withExtension: "html", subdirectory: "Resources/legal"),
        ]
        for case let url? in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                return LegalDoc(kind: kind, html: text)
            }
        }
        let fallback = "<html><body style=\"font:15px -apple-system;padding:24px\">协议内容读取失败，请在网页版查看。</body></html>"
        return LegalDoc(kind: kind, html: fallback)
    }
}

struct LegalView: View {
    let doc: LegalDoc
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            HTMLView(html: doc.html)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(doc.kind.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("关闭") { dismiss() }
                            .foregroundColor(Theme.primary)
                    }
                }
        }
    }
}

struct HTMLView: UIViewRepresentable {
    let html: String

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.isOpaque = false
        web.backgroundColor = .white
        web.scrollView.contentInsetAdjustmentBehavior = .always
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        web.loadHTMLString(html, baseURL: nil)
    }
}
