import SwiftUI

/// 钓点名称 + 名称右下角的查询状态小字。
/// 服务端地名查询期间显示「查询钓点……」，查询完成后自动消失。
struct SpotNameLabel: View {
    let name: String
    let isQuerying: Bool
    var font: Font = .system(size: 14.5, weight: .bold)
    var color: Color = Theme.ink
    var statusColor: Color = Theme.ink2
    var lineLimit: Int? = 1

    var body: some View {
        Text(name)
            .font(font)
            .foregroundColor(color)
            .lineLimit(lineLimit)
            .multilineTextAlignment(.leading)
            .padding(.bottom, isQuerying ? 9 : 0)
            .overlay(alignment: .bottomTrailing) {
                if isQuerying {
                    Text("查询钓点……")
                        .font(.system(size: 8.5, weight: .regular))
                        .foregroundColor(statusColor)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
    }
}
