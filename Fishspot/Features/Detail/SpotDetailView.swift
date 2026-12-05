import SwiftUI
import AVKit

struct SpotDetailView: View {
    let spot: Spot
    let namespace: Namespace.ID

    @EnvironmentObject var app: AppState
    @State private var index = 0
    @State private var renameText = ""
    @State private var showRename = false
    @State private var confirmDelete = false

    private var medias: [MediaItem] { spot.items }

    var body: some View {
        ZStack {
            Color(hex: 0x120C06).ignoresSafeArea()

            VStack(spacing: 0) {
                header

                if medias.isEmpty {
                    Spacer()
                    Text("这个钓点还没有素材")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.6))
                    Spacer()
                } else {
                    TabView(selection: $index) {
                        ForEach(Array(medias.enumerated()), id: \.element.id) { pair in
                            page(pair.element, isFirst: pair.offset == 0)
                                .tag(pair.offset)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))

                    footer
                }
            }
        }
        .alert("修改钓点名称", isPresented: $showRename) {
            TextField("钓点名称", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                Task { await app.renameSpot(spot, to: renameText) }
            }
        } message: {
            Text("最多 20 字")
        }
        .confirmationDialog("删除后不可恢复，确定删除「\(spot.name)」整个相册？",
                            isPresented: $confirmDelete,
                            titleVisibility: .visible) {
            Button("删除相册", role: .destructive) {
                Task { await app.deleteSpot(spot) }
            }
            Button("取消", role: .cancel) {}
        }
        .task {
            await app.refreshSpot(spot.id)
        }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(spot.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text("\(spot.count) 项 · \(spot.hasVideoFlag ? "含视频" : "照片")")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.55))
            }

            Spacer(minLength: 6)

            Button {
                Task { await app.toggleStar(spot) }
            } label: {
                Image(systemName: spot.starOn ? "star.fill" : "star")
                    .font(.system(size: 15))
                    .foregroundColor(spot.starOn ? Theme.accent : .white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    renameText = spot.name
                    showRename = true
                } label: {
                    Label("修改名称", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label("删除相册", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    // MARK: - 主图

    @ViewBuilder
    private func page(_ media: MediaItem, isFirst: Bool) -> some View {
        ZStack {
            Color.black

            if media.isVideo {
                if let url = APIClient.shared.mediaURL(media.viewPath) {
                    VideoPlayer(player: AVPlayer(url: url))
                        .aspectRatio(16 / 9, contentMode: .fit)
                } else {
                    missing
                }
            } else if let url = APIClient.shared.mediaURL(media.viewPath) {
                RemoteImage(url: url, contentMode: .fit)
                    .matchedGeometryEffect(
                        id: "cover-\(spot.id)",
                        in: namespace,
                        isSource: isFirst
                    )
            } else {
                missing
            }
        }
        .clipped()
    }

    private var missing: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 22))
            Text("素材加载失败")
                .font(.system(size: 12))
        }
        .foregroundColor(.white.opacity(0.5))
    }

    // MARK: - 底部

    private var footer: some View {
        VStack(spacing: 10) {
            if medias.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(Array(medias.enumerated()), id: \.element.id) { pair in
                            Button {
                                index = pair.offset
                            } label: {
                                RemoteImage(url: APIClient.shared.mediaURL(pair.element.thumbPath))
                                    .frame(width: 52, height: 52)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .stroke(pair.offset == index ? Theme.primary : Color.clear, lineWidth: 2)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            if let place = spot.place, !place.isEmpty {
                Text(place)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
            }
        }
        .padding(.bottom, 18)
        .padding(.top, 4)
    }

    private func close() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) {
            app.openedSpot = nil
        }
    }
}
