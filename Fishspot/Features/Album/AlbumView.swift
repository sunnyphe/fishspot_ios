import SwiftUI

struct AlbumView: View {
    let namespace: Namespace.ID
    @EnvironmentObject var app: AppState

    /// 仿微信聊天列表：点按后先高亮，进入详情期间保持，退回列表后短暂停留再淡出
    @State private var selectedKey: String?
    @State private var openTask: Task<Void, Never>?
    @State private var clearTask: Task<Void, Never>?

    private let cols = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        // 搜索框与筛选标签随相册列表一起滚动：放在滚动内容的最前面，
        // 向上滑时它们会和列表一起上移，最终被顶部标题栏遮住。
        Group {
            if app.albumLayout == .grid {
                gridScroll
            } else {
                // 列表形态用原生 List：左滑删除、右滑加星都走系统 swipeActions，
                // 手势与回弹由系统负责，比自己在 LazyVStack 上搓 DragGesture 稳。
                rowList
            }
        }
        .onChange(of: app.openedSpot?.key) { key in
            guard key == nil, let selected = selectedKey else { return }
            clearTask?.cancel()
            clearTask = Task { @MainActor in
                // 退回列表后保留一小会儿，让用户看到自己刚才是从哪个相册出来的
                try? await Task.sleep(nanoseconds: 280_000_000)
                guard !Task.isCancelled, selectedKey == selected else { return }
                withAnimation(.easeOut(duration: 0.28)) {
                    selectedKey = nil
                }
            }
        }
        .onDisappear {
            openTask?.cancel()
            clearTask?.cancel()
            selectedKey = nil
        }
    }

    /// 滚动内容的第一块：工具栏（搜索 + 布局切换）+ 筛选标签
    private var filterHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            tools
            filterBar
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 2)
        // 和网格同处一个 ScrollView 时，LazyVGrid 的命中区域会向上盖住头部：
        // 点搜索框 / 筛选标签时触摸被下面的头两个相册卡片截走。
        // 给头部实体背景 + 矩形命中区并抬高层级，让它先于网格接收这一块的触摸。
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(Theme.bg)
        .zIndex(1)
    }

    private var gridScroll: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                filterHeader

                if app.loading && app.spots.isEmpty {
                    ProgressView()
                        .tint(Theme.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else if app.filteredSpots.isEmpty {
                    emptyView
                } else {
                    LazyVGrid(columns: cols, spacing: 12) {
                        ForEach(app.filteredSpots, id: \.key) { spot in
                            SpotCard(spot: spot, layout: .grid, namespace: namespace,
                                     selected: selectedKey == spot.key)
                                .onTapGesture { open(spot) }
                                // 封面上的星标按钮撤掉后，网格形态用长按加星；
                                // 列表形态仍走系统右滑，两种手势各归各的习惯。
                                .contextMenu {
                                    Button {
                                        Task { await app.toggleStar(spot) }
                                    } label: {
                                        Label(spot.starOn ? "取消星标" : "星标",
                                              systemImage: spot.starOn ? "star.slash" : "star")
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            // 悬浮胶囊标签栏会占住底部约 78pt，留出足够滚到底的余量
            .padding(.bottom, 76)
        }
        .refreshable { await app.loadSpots() }
    }

    private var rowList: some View {
        List {
            filterHeader
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets())

            if app.loading && app.spots.isEmpty {
                ProgressView()
                    .tint(Theme.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 50)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if app.filteredSpots.isEmpty {
                emptyView
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(app.filteredSpots, id: \.key) { spot in
                    SpotCard(spot: spot, layout: app.albumLayout, namespace: namespace,
                             selected: selectedKey == spot.key)
                        .contentShape(Rectangle())
                        .onTapGesture { open(spot) }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4.5, leading: 12, bottom: 4.5, trailing: 12))
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Task { await app.deleteSpot(spot) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        // 未加星时才提供「右滑加星」；已加星的取消入口在行右侧实心星上
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if !spot.starOn {
                                Button {
                                    Task { await app.toggleStar(spot) }
                                } label: {
                                    Label("星标", systemImage: "star")
                                }
                                .tint(Theme.accent)
                            }
                        }
                }
            }

            // 底部给悬浮胶囊标签栏留出空间
            Color.clear
                .frame(height: 86)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets())
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await app.loadSpots() }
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

            // 展示方式收进一个按钮：点开后三选一（网格 / 图文列表 / 列表）
            Menu {
                ForEach(AlbumLayout.allCases) { l in
                    Button {
                        app.setAlbumLayout(l)
                    } label: {
                        Label(l.label, systemImage: app.albumLayout == l ? "checkmark" : l.icon)
                    }
                }
            } label: {
                Image(systemName: app.albumLayout.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Theme.primaryDark)
                    .frame(width: 38, height: 36)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Theme.line, lineWidth: 1)
                    )
            }
        }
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
            Text(emptyText)
                .font(.system(size: 13))
                .foregroundColor(Theme.ink2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 70)
        .padding(.horizontal, 30)
    }

    private var emptyText: String {
        let q = app.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if app.filter == "星标" && q.isEmpty { return "无星标相册" }
        return q.isEmpty ? "还没有钓点，点右上角「＋」添加第一处鱼获" : "没有匹配「\(app.query)」的钓点"
    }

    private func open(_ spot: Spot) {
        clearTask?.cancel()
        openTask?.cancel()
        // 先让卡片进入高亮态，下一帧再进入详情，形成「按下 → 打开」的反馈
        withAnimation(.easeIn(duration: 0.08)) {
            selectedKey = spot.key
        }
        openTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 110_000_000)
            guard !Task.isCancelled, app.openedSpot == nil else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                app.openedSpot = spot
            }
        }
    }
}

struct SpotCard: View {
    let spot: Spot
    let layout: AlbumLayout
    let namespace: Namespace.ID
    let selected: Bool
    @EnvironmentObject var app: AppState

    private var cornerRadius: CGFloat {
        switch layout {
        case .grid, .list: return 14
        case .text: return 12
        }
    }

    var body: some View {
        Group {
            switch layout {
            case .grid: gridBody
            case .list: listBody
            case .text: textBody
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.black.opacity(selected ? 0.09 : 0))
                .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 0.20), value: selected)
    }

    private var gridBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 封面骨架必须先把宽度钉在栅格列宽上。
            // cover 里的图是 aspectFill：遇到全景图或超长截图，它会按比例撑出
            // 比列宽更宽的尺寸；只写 .frame(height:) 时 SwiftUI 会沿用子视图的宽度，
            // 整张卡片被撑宽后溢出到相邻列——网格里表现为卡片两两重叠。
            // 用 Color.clear 作定宽底座 + overlay，再 clipped，宽度才真正锁在单元格内。
            Color.clear
                .frame(height: 118)
                .overlay { cover }
                .clipped()

            VStack(alignment: .leading, spacing: 6) {
                SpotNameLabel(name: spot.name,
                              isQuerying: app.isNamingSpot(spot),
                              font: .system(size: 14.5, weight: .bold),
                              color: Theme.ink,
                              statusColor: Theme.ink2,
                              lineLimit: 2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                freshBadge

                // 素材数从封面上挪到这里：不再压照片，但仍然一眼能看到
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
                    Spacer(minLength: 4)
                    Text("\(spot.count) 项")
                        .font(.system(size: 10.5))
                        .foregroundColor(Theme.ink2)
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
                SpotNameLabel(name: spot.name,
                              isQuerying: app.isNamingSpot(spot),
                              font: .system(size: 14.5, weight: .bold),
                              color: Theme.ink,
                              statusColor: Theme.ink2,
                              lineLimit: 1)
                HStack(spacing: 5) {
                    freshBadge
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
                // 服务端给的是「2026-12-10 21:53:00」，列表里只需要「12-10 21:53」
                Text(shortTime(spot.latest))
                    .font(.system(size: 11))
                    .foregroundColor(Theme.ink2)
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                // 未加星时不显示空心星：行内一个空星标只是噪音，加星入口放在「右滑」
                if spot.starOn {
                    Button {
                        Task { await app.toggleStar(spot) }
                    } label: {
                        Image(systemName: "star.fill")
                            .font(.system(size: 14))
                            .foregroundColor(Theme.accent)
                    }
                    .buttonStyle(.plain)
                }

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

    /// 纯文本列表：没有封面、没有拍摄时间，只留名称与素材数
    private var textBody: some View {
        HStack(spacing: 10) {
            SpotNameLabel(name: spot.name,
                          isQuerying: app.isNamingSpot(spot),
                          font: .system(size: 14.5, weight: .semibold),
                          color: Theme.ink,
                          statusColor: Theme.ink2,
                          lineLimit: 1)

            freshBadge

            Spacer(minLength: 6)

            if spot.starOn {
                Button {
                    Task { await app.toggleStar(spot) }
                } label: {
                    Image(systemName: "star.fill")
                        .font(.system(size: 13))
                        .foregroundColor(Theme.accent)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 3) {
                Image(systemName: "photo")
                    .font(.system(size: 9.5))
                Text("\(spot.count)")
                    .font(.system(size: 10.5))
            }
            .foregroundColor(Theme.ink2)
        }
        .padding(.horizontal, 13)
        .frame(height: 52)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.06), radius: 6, x: 0, y: 2)
    }

    /// 刚导入新建的钓点打个「新建」角标（5 分钟内有效）
    @ViewBuilder private var freshBadge: some View {
        if app.isFreshSpot(spot) {
            Text("新建")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.primary)
                .clipShape(Capsule())
        }
    }

    /// 「2026-12-10 21:53:00」→「12-10 21:53」；不是预期格式就原样返回
    private func shortTime(_ t: String?) -> String {
        guard let t = t, t.count >= 16 else { return t ?? "" }
        let start = t.index(t.startIndex, offsetBy: 5)
        let end = t.index(t.startIndex, offsetBy: 16)
        return String(t[start..<end])
    }

    private var cover: some View {
        ZStack(alignment: .topLeading) {
            // 最新一条素材若还只在手机里（还没上传完），封面读本机封面图，
            // 这样「导入完立刻就能在相册里看到这张照片」
            RemoteImage(path: spot.coverUrl ?? spot.items.first?.thumbPath,
                        localPath: spot.items.first?.localPoster,
                        rotation: spot.items.first?.rotation,
                        flip: spot.items.first?.flip)
                .matchedGeometryEffect(id: "cover-\(spot.key)", in: namespace)

            LinearGradient(
                colors: [Color.black.opacity(0.18), Color.clear, Color.black.opacity(0.22)],
                startPoint: .top,
                endPoint: .bottom
            )

            // 封面上不再放星标按钮：未加星时的空心星只是一个白色噪音方块，
            // 压在缩略图左上角最抢眼的位置，却什么信息也不给。
            // 星标入口改到「长按卡片」与列表右滑，已加星的状态在左下角用一颗实心星表示。
            //
            // 右下角的「📷 N」计数角标也撤了：它和行尾的素材数重复，还盖在照片上。
            // 两种形态各自在别处保留计数：列表在行尾，网格在卡片信息行最右。
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    if spot.hasVideoFlag {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(.white.opacity(0.92))
                    }
                    if spot.starOn {
                        Image(systemName: "star.fill")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.accent)
                            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    }
                    Spacer()
                }
                .padding(7)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.chipBg)
    }
}
