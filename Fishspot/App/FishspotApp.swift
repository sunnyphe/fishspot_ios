import SwiftUI

@main
struct FishspotApp: App {
    @StateObject private var app = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .preferredColorScheme(.light)
                .task { await app.boot() }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            if app.isBooting {
                VStack(spacing: 14) {
                    BrandLogo(width: 150)
                    ProgressView().tint(Theme.primary)
                }
            } else if app.account == nil {
                LoginView()
            } else if app.mustChangePwd {
                ForcePwdView()
            } else {
                MainView()
            }
        }
        .onChange(of: scenePhase) { phase in
            // 断点续传的命门：进后台先把手上的分片传完就停，
            // 回前台立刻重新排队，所以「划掉 App 再进来」也能接着传。
            switch phase {
            case .active:
                UploadManager.shared.resumeFromBackground()
            case .background:
                UploadManager.shared.pauseForBackground()
            default:
                break
            }
        }
    }
}
