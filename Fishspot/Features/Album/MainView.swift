import SwiftUI

struct MainView: View {
    @EnvironmentObject var app: AppState
    @Namespace private var ns

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                TopBar(namespace: ns)

                if app.tab == .album {
                    AlbumView(namespace: ns)
                } else {
                    SpotsMapView(namespace: ns)
                }
            }

            if let spot = app.openedSpot {
                SpotDetailView(spot: spot, namespace: ns)
                    .zIndex(20)
                    .transition(.opacity)
            }

            if let toast = app.toast {
                VStack {
                    Spacer()
                    ToastView(text: toast)
                }
                .zIndex(40)
                .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $app.showProfile) {
            ProfileSheet()
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $app.showUpload) {
            UploadSheet()
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: app.openedSpot?.id)
    }
}

@MainActor
struct TopBar: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState
    @ObservedObject private var uploads = UploadManager.shared

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if app.tab != .album { app.tab = .album }
            } label: {
                Image("BrandLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("回到钓点相册")

            navButton(.album)
            navButton(.map)

            Spacer(minLength: 4)

            Button {
                app.showUpload = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 30, height: 30)
                    .background(Theme.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if let badge = uploads.badgeText {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 14, minHeight: 14)
                                .background(Theme.danger)
                                .clipShape(Capsule())
                                .offset(x: 6, y: -6)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("导入素材")

            Button {
                app.showProfile = true
            } label: {
                ZStack {
                    Circle().fill(Theme.accent)
                    Text(String((app.account?.name ?? "钓").prefix(1)))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(Theme.ink)
                }
                .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("账号")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.line).frame(height: 1)
        }
    }

    private func navButton(_ tab: MainTab) -> some View {
        let active = app.tab == tab
        return Button {
            if app.tab != tab { app.tab = tab }
        } label: {
            Text(tab.rawValue)
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundColor(active ? Theme.primaryDark : Theme.ink2)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(active ? Theme.chipBg : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
