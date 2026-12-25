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
                .task {
                    if ProcessInfo.processInfo.environment["FS_SHOT"] == nil {
                        await app.checkAppVersion()
                    }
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

            if let info = app.updateInfo, info.isForced {
                ForceUpdateOverlay(info: info)
                    .zIndex(100)
            }
        }
        .alert("发现新版本 \(app.updateInfo?.version ?? "")", isPresented: $app.showOptionalUpdate) {
            Button("稍后", role: .cancel) {}
            Button("去更新") {
                app.openAppStore()
            }
        } message: {
            Text(app.updateInfo?.notes ?? "修复已知问题，优化使用体验。")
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


/// 强制更新遮罩：有新版本且服务端要求强制更新时，禁止继续使用直到跳转 App Store
struct ForceUpdateOverlay: View {
    let info: AppUpdateInfo
    @EnvironmentObject var app: AppState

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 16) {
                ZStack {
                    Circle().fill(Theme.chipBg)
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 34))
                        .foregroundColor(Theme.primary)
                }
                .frame(width: 68, height: 68)

                Text("发现新版本")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundColor(Theme.ink)
                Text("v\(info.version)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.primaryDark)

                Text(info.notes ?? "修复已知问题，优化使用体验。")
                    .font(.system(size: 13.5))
                    .foregroundColor(Theme.ink2)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)

                Button {
                    app.openAppStore()
                } label: {
                    Text("去 App Store 更新")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Theme.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)

                Text("更新完成后即可继续使用")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2.opacity(0.75))
            }
            .padding(22)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Color.black.opacity(0.22), radius: 24, y: 10)
            .padding(.horizontal, 32)
        }
    }
}
