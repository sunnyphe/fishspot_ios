import SwiftUI
import UIKit

@main
struct FishspotApp: App {
    @StateObject private var app: AppState

    init() {
        // 必须在 AppState 初始化前完成：属性初始化器会先读旧的本地偏好
        AppEnvironmentReset.resetIfNeeded()
        _app = StateObject(wrappedValue: AppState())

        // 顶部标题栏（方案 1「暖橙经典」）：白底 + 底部细线
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .white
        appearance.shadowColor = UIColor(Theme.line)
        appearance.titleTextAttributes = [
            .foregroundColor: UIColor(Theme.ink),
        ]
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        UINavigationBar.appearance().tintColor = UIColor(Theme.primaryDark)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .preferredColorScheme(.light)
                .task {
                    DebugLog.shared.bootstrap()
                    await app.boot()
                }
        }
    }
}

/// 启动等待页：橙色背景品牌图标，缓慢呼吸（放大 + 透明度），不显示文字和转圈
struct BootSplash: View {
    @State private var breathing = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            Image("BrandIcon")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 118, height: 118)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .shadow(color: Theme.primary.opacity(breathing ? 0.22 : 0.10),
                        radius: breathing ? 22 : 10, y: breathing ? 8 : 3)
                .scaleEffect(breathing ? 1.06 : 0.94)
                .opacity(breathing ? 1 : 0.74)
                .animation(.easeInOut(duration: 1.75).repeatForever(autoreverses: true), value: breathing)
        }
        .onAppear { breathing = true }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            if app.isBooting {
                BootSplash()
            } else if app.account == nil {
                LoginView()
            } else if app.mustChangePwd {
                ForcePwdView()
            } else {
                MainView()
            }
        }
        .onOpenURL { url in
            app.handleIncomingURL(url)
        }
        .onChange(of: scenePhase) { phase in
            // 断点续传的命门：进后台先把手上的分片传完就停，
            // 回前台立刻重新排队，所以「划掉 App 再进来」也能接着传。
            switch phase {
            case .active:
                DebugLog.info("App 回到前台")
                Task { @MainActor in
                    await MembershipStore.shared.refreshEntitlements()
                }
                UploadManager.shared.resumeFromBackground()
                ShareManager.shared.resumeFromBackground()
                SyncService.shared.retryProvisionalNamesIfNeeded(force: true)
                app.processPendingShareIfNeeded()
            case .background:
                DebugLog.info("App 进入后台")
                DebugLog.shared.flushNow()
                UploadManager.shared.pauseForBackground()
            default:
                break
            }
        }
    }
}
