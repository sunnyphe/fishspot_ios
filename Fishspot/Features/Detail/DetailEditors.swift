import SwiftUI

/// 鱼种多选：候选来自接口（最近使用 + 常见鱼种），库里没有的直接输入添加。
/// 交互对齐网页 `.sp-card`：点候选选中/取消，已选条可点 × 移除。
struct SpeciesPicker: View {
    let title: String
    let initial: [String]
    let onSave: ([String]) -> Void

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selected: [String]
    @State private var keyword = ""
    @State private var loading = true

    init(title: String, initial: [String], onSave: @escaping ([String]) -> Void) {
        self.title = title
        self.initial = initial
        self.onSave = onSave
        // 老数据里可能存着带顿号的一整串，先在本地拆干净，保存时自然就写回干净的值
        _selected = State(initialValue: SpeciesRules.normalize(initial))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    selectedBox
                    input
                    if loading {
                        Text("正在加载候选…")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.ink2)
                    } else {
                        if !recent.isEmpty { group("最近使用", recent) }
                        if !library.isEmpty { group("常见鱼种", library) }
                        if recent.isEmpty && library.isEmpty { addCustom }
                    }
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.ink2)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        onSave(selected)
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.primary)
                }
            }
        }
        .task {
            await app.loadSpeciesCandidates()
            loading = false
        }
    }

    private var selectedBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("已选 \(selected.count) 项")
                .font(.system(size: 12))
                .foregroundColor(Theme.ink2)
            if selected.isEmpty {
                Text("还没有选择鱼种")
                    .font(.system(size: 12.5))
                    .foregroundColor(Theme.ink2.opacity(0.7))
            } else {
                FlowRow(spacing: 8) {
                    ForEach(selected, id: \.self) { name in
                        Button {
                            selected.removeAll { $0 == name }
                        } label: {
                            HStack(spacing: 3) {
                                Text(name)
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                            }
                            .font(.system(size: 12.5))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Theme.primary)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var input: some View {
        HStack(spacing: 8) {
            TextField("输入鱼种名称后添加", text: $keyword)
                .font(.system(size: 14))
                .submitLabel(.done)
                .onSubmit { addKeyword() }
            if !keyword.trimmingCharacters(in: .whitespaces).isEmpty {
                Button("添加") { addKeyword() }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.primary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Theme.line, lineWidth: 1)
        )
    }

    private func group(_ title: String, _ items: [SpeciesItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(Theme.ink2)
            FlowRow(spacing: 8) {
                ForEach(items) { item in
                    let on = selected.contains(item.name)
                    Button {
                        toggle(item.name)
                    } label: {
                        Text(item.name)
                            .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                            .foregroundColor(on ? .white : Theme.ink)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(on ? Theme.primary : Color.white)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(on ? Color.clear : Theme.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var addCustom: some View {
        Text("没有匹配的候选，在上方输入后点「添加」")
            .font(.system(size: 12))
            .foregroundColor(Theme.ink2)
    }

    private var recent: [SpeciesItem] { filtered.filter { $0.isUsed } }
    private var library: [SpeciesItem] { filtered.filter { !$0.isUsed } }

    private var filtered: [SpeciesItem] {
        // 候选里可能还留着带标点的老名字：显示前统一洗干净，重名的合成一条
        var seen = Set<String>()
        let base: [SpeciesItem] = app.speciesCandidates.compactMap { item in
            let name = SpeciesRules.clean(item.name)
            guard !name.isEmpty, !seen.contains(name) else { return nil }
            seen.insert(name)
            return SpeciesItem(name: name, count: item.count, used: item.used)
        }
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(kw) }
    }

    private func toggle(_ raw: String) {
        let name = SpeciesRules.clean(raw)
        guard !name.isEmpty else { return }
        if let i = selected.firstIndex(of: name) {
            selected.remove(at: i)
        } else {
            selected.append(name)
        }
    }

    private func addKeyword() {
        // 允许一次输入「鲫鱼、鲤鱼」：按标点拆成多个，存进去的每个名字都不带符号
        let names = SpeciesRules.split(keyword)
        guard !names.isEmpty else { return }
        for name in names where !selected.contains(name) {
            selected.append(name)
        }
        keyword = ""
    }
}

/// 备注编辑：钓点与单条素材共用，最多 200 字
struct NoteEditor: View {
    let title: String
    let hint: String
    let initial: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(title: String, hint: String, initial: String, onSave: @escaping (String) -> Void) {
        self.title = title
        self.hint = hint
        self.initial = initial
        self.onSave = onSave
        _text = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text(hint)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2)
                    .lineSpacing(3)

                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("写点什么…")
                            .font(.system(size: 14))
                            .foregroundColor(Theme.ink2.opacity(0.45))
                            .padding(.top, 8)
                            .padding(.leading, 5)
                    }
                    TextEditor(text: $text)
                        .font(.system(size: 14))
                        .frame(minHeight: 150)
                        .scrollContentBackground(.hidden)
                }
                .padding(8)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.line, lineWidth: 1)
                )

                HStack {
                    Text("\(text.count) / 200")
                        .font(.system(size: 11.5))
                        .foregroundColor(text.count > 200 ? Theme.danger : Theme.ink2)
                    Spacer()
                }

                Spacer()
            }
            .padding(16)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.ink2)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        onSave(String(text.prefix(200)))
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(text.count > 200 ? Theme.ink2.opacity(0.4) : Theme.primary)
                    .disabled(text.count > 200)
                }
            }
        }
    }
}

/// 改名弹层：钓点与素材共用，1–20 字
struct RenameSheet: View {
    let title: String
    let hint: String
    let initial: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(title: String, hint: String, initial: String, onSave: @escaping (String) -> Void) {
        self.title = title
        self.hint = hint
        self.initial = initial
        self.onSave = onSave
        _text = State(initialValue: initial)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { (1...20).contains(trimmed.count) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(hint)
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2)
                    .lineSpacing(3)

                TextField("请输入名称", text: $text)
                    .font(.system(size: 15))
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Theme.line, lineWidth: 1)
                    )

                Text("\(trimmed.count) / 20")
                    .font(.system(size: 11.5))
                    .foregroundColor(valid ? Theme.ink2 : Theme.danger)

                Spacer()
            }
            .padding(16)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.ink2)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        onSave(trimmed)
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(valid ? Theme.primary : Theme.ink2.opacity(0.4))
                    .disabled(!valid)
                }
            }
        }
    }
}

/// 简单的「自动换行」布局：SwiftUI 没有内置 FlowLayout（iOS 16 才有 Layout 协议），
/// 用 Layout 实现一个，供鱼种 chips 使用。
struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 320
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
