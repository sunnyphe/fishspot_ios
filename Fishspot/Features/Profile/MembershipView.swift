import Foundation
import SwiftUI

/// 「我的 → 成为会员 / 会员中心」：
/// 非会员展示权益对比与月付 / 年付订阅；已是会员时切换为会员状态页，
/// 月度会员额外给出「订阅年度会员」的入口。
@MainActor
struct MembershipView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject private var store = MembershipStore.shared

    private let monthlyFallback = "¥4.80 / 月"
    private let yearlyFallback = "¥49.80 / 年"

    /// 本机 StoreKit 订阅优先，其次取服务端授予的会员方案。
    private var effectivePlanID: String? {
        if let active = store.activeProductID { return active }
        guard store.serverMember else { return nil }
        switch store.serverMemberPlan {
        case "monthly": return MembershipStore.monthlyID
        case "yearly": return MembershipStore.yearlyID
        default: return nil
        }
    }

    private var isMonthlyMember: Bool {
        effectivePlanID == MembershipStore.monthlyID
    }

    private var isYearlyMember: Bool {
        effectivePlanID == MembershipStore.yearlyID
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.isMember {
                    memberHeroCard
                    memberStatusCard
                    if isMonthlyMember {
                        upgradeCard
                    }
                } else {
                    heroCard
                    if store.isExpiredMember { expiredCard }
                    compareCard
                    plansSection
                }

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
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(store.isMember ? "会员中心"
                         : (store.isExpiredMember ? "续费会员" : "成为会员"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await app.refreshMembership()
            await store.load()
            await store.refreshEntitlements()
        }
    }

    // MARK: - 非会员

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
                Text(store.isExpiredMember ? "续费小包钓点会员" : "成为小包钓点会员")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                Text(store.isExpiredMember
                     ? "会员已到期：已同步至云端的素材仍可查看和下载，云端备份已暂停；续费后恢复云端同步与备份。"
                     : "开通后即可使用云端同步，照片视频在手机与云端自动保持一致。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.white.opacity(0.9))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(heroBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.primaryDark.opacity(0.25), radius: 12, x: 0, y: 6)
    }

    private var heroBackground: LinearGradient {
        LinearGradient(
            colors: [Theme.primary, Theme.primaryDark],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var compareCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("会员与非会员")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.ink)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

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

            compareRow(title: "云端同步", free: "不支持", pro: "支持")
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
            Text("选择订阅方式")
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
                subtitle: "折合约 ¥4.15 / 月，更划算",
                badge: "推荐"
            )
        }
    }

    private func priceText(id: String, fallback: String) -> String {
        // 会员中心统一展示人民币：StoreKit 的 displayPrice 会跟随 Apple ID 所在店面
        // （美区账号会显示成 $0.99）。中国区定价与 fallback 保持一致，非 CNY 店面直接显示人民币价。
        guard let product = store.product(for: id) else { return fallback }
        if product.priceFormatStyle.currencyCode == "CNY" {
            let formatter = NumberFormatter()
            formatter.numberStyle = .currency
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.currencyCode = "CNY"
            return formatter.string(from: NSDecimalNumber(decimal: product.price)) ?? fallback
        }
        return fallback
    }

    /// 会员到期提示：明确当前仅保留云端素材查看/下载，不再提供云端备份
    private var expiredCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("会员已到期")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.ink)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
            memberBenefitRow(icon: "arrow.down.circle.fill",
                             title: "云端已有素材",
                             value: "可查看和下载",
                             tint: Theme.ok)
            Divider().padding(.horizontal, 14)
            memberBenefitRow(icon: "icloud.slash.fill",
                             title: "云端同步与备份",
                             value: "已暂停",
                             tint: Theme.primaryDark)
            if store.serverMemberExpiresAt > 0 {
                Divider().padding(.horizontal, 14)
                memberBenefitRow(icon: "calendar",
                                 title: "到期时间",
                                 value: Self.dateText(Date(timeIntervalSince1970: Double(store.serverMemberExpiresAt) / 1000)),
                                 tint: Theme.ink2)
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)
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
                    Text(active ? "当前订阅中"
                         : (store.isExpiredMember ? "续费\(title)" : "订阅\(title)"))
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

    // MARK: - 会员

    private var planLabel: String {
        if isYearlyMember { return "年度会员" }
        if isMonthlyMember { return "月度会员" }
        return "会员已开通"
    }

    private var memberHeroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    Circle().fill(Color.white.opacity(0.24))
                    Image(systemName: "crown.fill")
                        .font(.system(size: 22))
                        .foregroundColor(Color(red: 1.0, green: 0.89, blue: 0.55))
                }
                .frame(width: 50, height: 50)

                VStack(alignment: .leading, spacing: 4) {
                    Text("小包钓点会员")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.white)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text(planLabel)
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                Text("已生效")
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.2))
                    .clipShape(Capsule())
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Color.black.opacity(0.16))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [Color(red: 0.80, green: 0.46, blue: 0.12), Theme.primaryDark],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.primaryDark.opacity(0.28), radius: 12, x: 0, y: 6)
    }

    private var memberStatusCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("我的会员权益")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.ink)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)

            memberBenefitRow(icon: "icloud.fill",
                             title: "云端同步",
                             value: "已开启",
                             tint: Theme.ok)

            Divider().padding(.horizontal, 14)

            memberBenefitRow(icon: "creditcard.fill",
                             title: "当前方案",
                             value: planLabel,
                             tint: Theme.primary)

            if store.activeProductID != nil, let expiry = store.activeExpirationDate {
                Divider().padding(.horizontal, 14)
                memberBenefitRow(icon: "calendar",
                                 title: "有效期至",
                                 value: Self.dateText(expiry),
                                 tint: Theme.ink2)
            }
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.08), radius: 10, x: 0, y: 4)
    }

    private func memberBenefitRow(icon: String, title: String, value: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(Theme.primary)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 13.5))
                .foregroundColor(Theme.ink)
            Spacer(minLength: 0)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tint)
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
    }

    /// 月度会员：突出展示可订阅为年度会员的按钮
    private var upgradeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("订阅年度会员")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(Theme.ink)
                        Text("更划算")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.primary)
                            .clipShape(Capsule())
                    }
                    Text("当前为按月订阅，订阅年度会员后折合约 ¥4.17 / 月。")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.ink2)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text(priceText(id: MembershipStore.yearlyID, fallback: yearlyFallback))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(Theme.primaryDark)
            }

            Button {
                Task { await store.purchase(MembershipStore.yearlyID) }
            } label: {
                HStack(spacing: 6) {
                    if store.purchasing {
                        ProgressView().tint(.white)
                    }
                    Text("订阅为年度会员")
                        .font(.system(size: 14.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(Theme.primary)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(store.purchasing)

            Text("订阅将通过 App Store 处理；如需取消原月度订阅，可在系统「订阅」中管理。")
                .font(.system(size: 11))
                .foregroundColor(Theme.ink2)
                .lineSpacing(2)
        }
        .padding(14)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.primary.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: Theme.ink.opacity(0.06), radius: 8, x: 0, y: 3)
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
