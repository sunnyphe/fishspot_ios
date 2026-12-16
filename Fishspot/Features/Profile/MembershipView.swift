import SwiftUI

/// 「我的 → 成为会员」：非会员与会员权益对比 + 月付 / 年付订阅
@MainActor
struct MembershipView: View {
    @ObservedObject private var store = MembershipStore.shared

    private let monthlyFallback = "¥4.99 / 月"
    private let yearlyFallback = "¥49.99 / 年"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                heroCard
                compareCard
                plansSection
                if !store.message.isEmpty {
                    Text(store.message)
                        .font(.system(size: 12.5))
                        .foregroundColor(store.isMember ? Theme.ok : Theme.primaryDark)
                        .padding(.horizontal, 4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    Task { await store.restore() }
                } label: {
                    Text("恢复已购买的订阅")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Theme.primaryDark)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                }
                .buttonStyle(.plain)
                .disabled(store.purchasing)

                Text("非会员的相册与素材只保存在本机，不会上传云端，卸载 App 会一并清除。订阅会自动续期，可在 App Store 的账户设置中随时取消。当前为未签名测试包时无法完成真实扣款，正式上架并配置 App Store 商品后即可订阅。")
                    .font(.system(size: 11.5))
                    .foregroundColor(Theme.ink2.opacity(0.8))
                    .lineSpacing(3)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("成为会员")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await store.load()
            await store.refreshEntitlements()
        }
    }

    private var heroCard: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(Color.white.opacity(0.22))
                Image(systemName: "crown.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.white)
            }
            .frame(width: 50, height: 50)

            VStack(alignment: .leading, spacing: 4) {
                Text(store.isMember ? "小包钓点会员" : "成为小包钓点会员")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                Text(store.isMember ? "会员权益已生效：相册自动云端同步，可查看历史卫星影像。" : "非会员也可在本机不限量管理相册与素材；开通会员解锁云端同步与历史卫星影像。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.white.opacity(0.9))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [Theme.primary, Theme.primaryDark],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.primaryDark.opacity(0.25), radius: 12, x: 0, y: 6)
    }

    private var compareCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("会员与非会员")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.ink)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

            // 表头
            HStack {
                Text("权益")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("非会员")
                    .frame(width: 92, alignment: .center)
                Text("会员")
                    .frame(width: 92, alignment: .center)
                    .foregroundColor(Theme.primaryDark)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(Theme.ink2)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.bg)

            compareRow(title: "相册与素材数量", free: "不限", pro: "不限")
            Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 14)
            compareRow(title: "本地素材管理", free: "支持", pro: "支持")
            Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 14)
            compareRow(title: "云端同步（多设备）", free: "不支持", pro: "支持")
            Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 14)
            compareRow(title: "历史卫星影像", free: "不支持", pro: "支持")
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)
    }

    private func compareRow(title: String, free: String, pro: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13.5))
                .foregroundColor(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(free)
                .font(.system(size: 12.5))
                .foregroundColor(Theme.ink2)
                .frame(width: 92, alignment: .center)
            Text(pro)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.primary)
                .frame(width: 92, alignment: .center)
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
    }

    private var plansSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.isMember ? "会员订阅" : "选择订阅方式")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.ink)
                .padding(.horizontal, 4)

            planCard(
                id: MembershipStore.monthlyID,
                title: "按月订阅",
                price: priceText(id: MembershipStore.monthlyID, fallback: monthlyFallback),
                subtitle: "每月自动续期，随时可取消",
                badge: nil
            )
            planCard(
                id: MembershipStore.yearlyID,
                title: "按年订阅",
                price: priceText(id: MembershipStore.yearlyID, fallback: yearlyFallback),
                subtitle: "折合约 ¥4.17 / 月，更划算",
                badge: "推荐"
            )
        }
    }

    private func priceText(id: String, fallback: String) -> String {
        guard let product = store.product(for: id) else { return fallback }
        return product.displayPrice
    }

    private func planCard(id: String, title: String, price: String, subtitle: String, badge: String?) -> some View {
        let active = store.activeProductID == id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(Theme.ink)
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.primary)
                                .clipShape(Capsule())
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.ink2)
                }
                Spacer()
                Text(price)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Theme.primaryDark)
            }

            Button {
                Task { await store.purchase(id) }
            } label: {
                HStack(spacing: 6) {
                    if store.purchasing {
                        ProgressView()
                            .tint(.white)
                    }
                    Text(active ? "当前订阅中" : "订阅\(title)")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(active ? Theme.ok : Theme.primary)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(store.purchasing || active)
        }
        .padding(14)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(badge != nil ? Theme.primary.opacity(0.55) : Theme.line, lineWidth: 1)
        )
        .shadow(color: Theme.ink.opacity(0.06), radius: 8, x: 0, y: 3)
    }
}
