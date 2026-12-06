import SwiftUI

struct AlbumView: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState

    private let cols = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        // 工具栏与筛选条固定在顶部，不再跟着相册列表滚：
        // 早先它们和网格挤在同一个 ScrollView 里，滚动容器的命中区域与绘制位置对不上，
        // 点「全部 / 星标 / 缩略图-列表」全落空——实际点到了下面的头两个相册卡片，
        // 表现为「点筛选反而打开了相册」。拆成上下两块之后各自独立命中，问题消失。
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                tools
                filterBar
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 9)
            .background(Theme.bg)
            .zIndex(1)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if app.loading && app.spots.isEmpty {
                        ProgressView()
                            .tint(Theme.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else if app.filteredSpots.isEmpty {
                        emptyView
                    } else if app.listMode {
                        LazyVStack(spacing: 9) {
                            ForEach(app.filteredSpots, id: \.key) { spot in
                                SpotCard(spot: spot, listMode: true, namespace: namespace)
                                    .onTapGesture { open(spot) }
                            }
                        }
                    } else {
                        LazyVGrid(columns: cols, spacing: 12) {
                            ForEach(app.filteredSpots, id: \.key) { spot in
                                SpotCard(spot: spot, listMode: false, namespace: namespace)
                                    .onTapGesture { open(spot) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 28)
            }
            .refreshable { await app.loadSpots() }
        }
    }

    // MARK: - 工具行

    private var tools: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.ink2.opacity(0.7))
                TextField("搜索钓点、鱼种、备注", text: $app.query)
                    .font(.system(size: 13.5))
                    .submitLabel(.search)
                if !app.query.isEmpty {
                    Button {
                        app.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(Theme.ink2.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Theme.line, lineWidth: 1)
            )

            HStack(spacing: 2) {
                viewToggle(list: false, icon: "square.grid.2x2")
                viewToggle(list: true, icon: "list.bullet")
            }
            .padding(2)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Theme.line, lineWidth: 1)
            )
        }
    }

    private func viewToggle(list: Bool, icon: String) -> some View {
        let active = app.listMode == list
        return Button {
            app.listMode = list
            UserDefaults.standard.set(list, forKey: "fs_albumList")
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(active ? .white : Theme.ink2)
                .frame(width: 32, height: 34)
                .background(active ? Theme.primary : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 筛选

    private var filterBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(app.filters, id: \.self) { name in
                        let active = app.filter == name
                        let count = facetCount(name)
                        Button {
                            app.filter = name
                        } label: {
                            HStack(spacing: 4) {
                                if name == "星标" {
                                    Image(systemName: active ? "star.fill" : "star")
                                        .font(.system(size: 10))
                                }
                                Text(count > 0 && name != "全部" && name != "星标" ? "\(name) \(count)" : name)
                                    .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                            }
                            .foregroundColor(active ? .white : Theme.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(active ? Theme.primary : Color.white)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(active ? Color.clear : Theme.line, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }

            sortMenu
        }
    }

    /// 排序：网页是 filter-bar 末尾的下拉框，手机端固定在右侧不跟着 chips 滚
    private var sortMenu: some View {
        Menu {
            ForEach(SpotSort.allCases) { s in
                Button {
                    app.setSort(s)
                } label: {
                    if app.sort == s {
                        Label(s.label, systemImage: "checkmark")
                    } else {
                        Text(s.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10, weight: .semibold))
                Text(app.sort.label)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundColor(Theme.primaryDark)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(Color.white)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Theme.line, lineWidth: 1))
        }
    }

    private func facetCount(_ name: String) -> Int {
        guard let f = app.facets.first(where: { $0.name == name }) else { return 0 }
        return f.count
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "fish")
                .font(.system(size: 34))
                .foregroundColor(Theme.ink2.opacity(0.35))
            Text(app.query.isEmpty ? "还没有钓点，点右上角上传添加第一处鱼获" : "没有匹配「\(app.query)」的钓点")
                .font(.system(size: 13))
                .foregroundColor(Theme.ink2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 70)
        .padding(.horizontal, 30)
    }

    private func open(_ spot: Spot) {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            app.openedSpot = spot
        }
    }
}

struct SpotCard: View {
    let spot: Spot
    let listMode: Bool
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState
    /// 本地刚建的钓点里还排着队上传的素材，要在封面上看得见
    @ObservedObject private var uploads = UploadManager.shared

    var body: some View {
        if listMode { listBody } else { gridBody }
    }

    private var gridBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            cover
                .frame(height: 118)
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                Text(spot.name)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(Theme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !spot.speciesList.isEmpty || (spot.starredMedia ?? 0) > 0 {
                    HStack(spacing: 5) {
                        ForEach(spot.speciesList.prefix(3), id: \.self) { sp in
                            Text(sp)
                                .font(.system(size: 10.5))
                                .foregroundColor(Theme.primaryDark)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Theme.chipBg)
                                .clipShape(Capsule())
                        }
                        // 素材被星标的条数，与网页 `★ N` 那个 tag 一致
                        if let starred = spot.starredMedia, starred > 0 {
                            Text("★ \(starred)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(Color(hex: 0x8A6414))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color(hex: 0xFBF0DC))
                                .clipShape(Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.top, 9)
            .padding(.bottom, 12)
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.09), radius: 9, x: 0, y: 4)
    }

    private var listBody: some View {
        HStack(spacing: 0) {
            cover
                .frame(width: 92, height: 84)
                .clipped()

            VStack(alignment: .leading, spacing: 5) {
                Text(spot.name)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(Theme.ink)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    ForEach(spot.speciesList.prefix(2), id: \.self) { sp in
                        Text(sp)
                            .font(.system(size: 10.5))
                            .foregroundColor(Theme.primaryDark)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Theme.chipBg)
                            .clipShape(Capsule())
                    }
                }
                Text(spot.latest ?? "")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.ink2)
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Button {
                    Task { await app.toggleStar(spot) }
                } label: {
                    Image(systemName: spot.starOn ? "star.fill" : "star")
                        .font(.system(size: 14))
                        .foregroundColor(spot.starOn ? Theme.accent : Theme.ink2.opacity(0.5))
                }
                .buttonStyle(.plain)

                HStack(spacing: 3) {
                    Image(systemName: "photo")
                        .font(.system(size: 9.5))
                    Text("\(spot.count)")
                        .font(.system(size: 10.5))
                }
                .foregroundColor(Theme.ink2)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(hex: 0xF7EFE6))
                .clipShape(Capsule())
            }
            .padding(.trailing, 11)
        }
        .frame(height: 84)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.07), radius: 7, x: 0, y: 3)
    }

    private var waitingUploads: Int { uploads.pendingCount(forSpot: spot.uuid ?? "") }

    private var cover: some View {
        ZStack(alignment: .topLeading) {
            // 最新一条素材若还只在手机里（还没上传完），封面读本机封面图，
            // 这样「导入完立刻就能在相册里看到这张照片」
            RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath,
                        localPath: spot.items.first?.localPoster)
                .matchedGeometryEffect(id: "cover-\(spot.key)", in: namespace)

            LinearGradient(
                colors: [Color.black.opacity(0.18), Color.clear, Color.black.opacity(0.22)],
                startPoint: .top,
                endPoint: .bottom
            )

            Button {
                Task { await app.toggleStar(spot) }
            } label: {
                Image(systemName: spot.starOn ? "star.fill" : "star")
                    .font(.system(size: 12))
                    .foregroundColor(spot.starOn ? Theme.accent : .white)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.88))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(7)

            VStack {
                Spacer()
                HStack {
                    if spot.hasVideoFlag {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(.white.opacity(0.92))
                    }
                    Spacer()
                    if waitingUploads > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.circle")
                                .font(.system(size: 9.5))
                            Text("待传 \(waitingUploads)")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.primary.opacity(0.92))
                        .clipShape(Capsule())
                    }
                    HStack(spacing: 3) {
                        Image(systemName: "photo")
                            .font(.system(size: 9.5))
                        Text("\(spot.count)")
                            .font(.system(size: 10.5))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.32))
                    .clipShape(Capsule())
                }
                .padding(7)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.chipBg)
    }
}
