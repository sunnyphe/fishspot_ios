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
    }
}
