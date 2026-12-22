import Foundation
import StoreKit

/// 会员订阅（StoreKit 2）。
/// App Store Connect 还没配置商品时，商品列表为空，页面仍会展示价格说明，
/// 点订阅会给出明确提示而不是静默失败。
@MainActor
final class MembershipStore: ObservableObject {
    static let shared = MembershipStore()

    static let monthlyID = "com.pheapp.fishspot.member.monthly"
    static let yearlyID = "com.pheapp.fishspot.member.yearly"

    @Published private(set) var products: [Product] = []
    @Published private(set) var activeProductID: String?
    @Published private(set) var activeExpirationDate: Date?
    @Published private(set) var loading = false
    @Published private(set) var purchasing = false
    @Published var message = ""
    /// 当前登录账号在服务端是否拥有会员资格（和本机 StoreKit 订阅取并集）。
    @Published private(set) var serverMember = false
    /// 服务端会员方案：monthly / yearly（空字符串表示未指定）。
    @Published private(set) var serverMemberPlan = ""
    /// 最终会员状态：App Store 订阅或服务端授予，任一有效即为会员。
    @Published private(set) var isMember = false

    private init() {
        Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                do {
                    let transaction = try self.checkVerified(result)
                    await transaction.finish()
                    await self.refreshEntitlements()
                } catch {
                    // 无效交易直接忽略，下次进入页面仍会重新核对
                }
            }
        }
        Task {
            await load()
            await refreshEntitlements()
        }
    }

    func setServerMember(_ value: Bool, plan: String = "") {
        let normalizedPlan = value ? plan.lowercased() : ""
        guard serverMember != value || serverMemberPlan != normalizedPlan else { return }
        serverMember = value
        serverMemberPlan = normalizedPlan
        recomputeMembership()
    }

    private func recomputeMembership() {
        isMember = activeProductID != nil || serverMember
    }

    func product(for id: String) -> Product? {
        products.first { $0.id == id }
    }

    func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let fetched = try await Product.products(for: [Self.monthlyID, Self.yearlyID])
            products = fetched.sorted { $0.price < $1.price }
        } catch {
            // 无网络或未配置商品：保持静态价格展示
        }
    }

    func refreshEntitlements() async {
        var active: String?
        var expiry: Date?
        for await result in Transaction.currentEntitlements {
            guard let transaction = try? checkVerified(result) else { continue }
            guard transaction.revocationDate == nil else { continue }
            if let exp = transaction.expirationDate, exp < Date() { continue }
            if transaction.productID == Self.monthlyID || transaction.productID == Self.yearlyID {
                // 同时存在多月/多年时优先按年度会员展示
                if active == Self.yearlyID, transaction.productID == Self.monthlyID { continue }
                active = transaction.productID
                expiry = transaction.expirationDate
            }
        }
        activeProductID = active
        activeExpirationDate = expiry
        recomputeMembership()
    }

    func purchase(_ id: String) async {
        message = ""
        guard let product = product(for: id) else {
            message = "App Store 商品尚未配置，暂时无法订阅。"
            return
        }
        guard !purchasing else { return }
        purchasing = true
        defer { purchasing = false }
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                await transaction.finish()
                await refreshEntitlements()
                message = "会员已开通，感谢支持！"
            case .userCancelled:
                break
            case .pending:
                message = "订阅正在等待确认，完成后会自动生效。"
            @unknown default:
                break
            }
        } catch {
            message = "订阅失败：\(error.localizedDescription)"
        }
    }

    func restore() async {
        message = ""
        guard !purchasing else { return }
        purchasing = true
        defer { purchasing = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            message = isMember ? "已恢复会员权益。" : "没有找到可恢复的订阅。"
        } catch {
            message = "恢复失败：\(error.localizedDescription)"
        }
    }

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, _):
            throw MembershipError.verificationFailed
        case .verified(let value):
            return value
        }
    }
}

enum MembershipError: LocalizedError {
    case verificationFailed

    var errorDescription: String? {
        "交易校验失败"
    }
}
