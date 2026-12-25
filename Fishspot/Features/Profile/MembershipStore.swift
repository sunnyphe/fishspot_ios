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
    /// 服务端标记：曾经是会员但当前已到期/不再续费。
    @Published private(set) var serverMemberExpired = false
    /// 服务端返回的会员到期时间（毫秒时间戳，0 表示不适用）。
    @Published private(set) var serverMemberExpiresAt = 0
    /// 本机 App Store 交易历史中存在该订阅（含已过期/已退款）。
    @Published private(set) var hasPurchaseHistory = false
    /// 最终会员状态：App Store 订阅或服务端授予，任一有效即为会员。
    @Published private(set) var isMember = false
    /// 曾经是付费会员但当前已失效：仅可查看/下载已同步至云端的素材，不能再做云端备份。
    @Published private(set) var isExpiredMember = false

    /// 当前登录账号 ID（用于 StoreKit appAccountToken 与服务端通知关联）
    var accountId: Int?
    /// 服务端核验交易后返回最新账号信息时回调（AppState 用它更新 account/mediaToken）
    var onServerAccountUpdated: ((Account) -> Void)?

    /// 本机订阅账号关联 token：00000000-0000-0000-0000-<12 位十六进制账号 ID>
    private var appAccountToken: UUID? {
        guard let id = accountId, id > 0 else { return nil }
        return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012llx", UInt64(id)))
    }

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

    func setServerMember(_ value: Bool, plan: String = "", expired: Bool = false,
                         expiresAt: Int = 0) {
        let normalizedPlan = value ? plan.lowercased() : ""
        let normalizedExpired = value ? false : expired
        let normalizedExpires = max(0, expiresAt)
        guard serverMember != value || serverMemberPlan != normalizedPlan
                || serverMemberExpired != normalizedExpired
                || serverMemberExpiresAt != normalizedExpires else { return }
        serverMember = value
        serverMemberPlan = normalizedPlan
        serverMemberExpired = normalizedExpired
        serverMemberExpiresAt = normalizedExpires
        recomputeMembership()
    }

    /// 退出登录：清掉账号维度的会员状态（本机订阅凭证仍由 StoreKit 管理）
    func resetForLogout() {
        serverMember = false
        serverMemberPlan = ""
        serverMemberExpired = false
        serverMemberExpiresAt = 0
        hasPurchaseHistory = false
        accountId = nil
        recomputeMembership()
    }

    private func recomputeMembership() {
        isMember = activeProductID != nil || serverMember
        isExpiredMember = !isMember && (serverMemberExpired || hasPurchaseHistory)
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

        // 遍历全部交易：找出最近一次订阅（含已过期/退款），用于判断「曾经是会员」
        // 并把签名交易上报服务端，由服务端验签后写入会员状态。
        var latestDate = Date.distantPast
        var latestJWS: String?
        var history = false
        for await result in Transaction.all {
            guard let transaction = try? checkVerified(result) else { continue }
            guard transaction.productID == Self.monthlyID || transaction.productID == Self.yearlyID else { continue }
            history = true
            let stamp = transaction.expirationDate ?? transaction.purchaseDate
            if latestJWS == nil || stamp > latestDate {
                latestDate = stamp
                latestJWS = result.jwsRepresentation
            }
        }
        hasPurchaseHistory = history
        recomputeMembership()
        if let jws = latestJWS {
            await reportTransaction(jws)
        }
    }

    /// 把 StoreKit 签名交易上报服务端核验；失败（离线/测试环境）不打断本地状态
    private func reportTransaction(_ jws: String) async {
        guard !jws.isEmpty, APIClient.shared.token != nil else { return }
        struct Resp: Decodable { let ok: Bool?; let account: Account? }
        do {
            let resp: Resp = try await APIClient.shared.post(
                "/api/me/membership/appstore", json: ["signedTransaction": jws])
            if let acc = resp.account {
                setServerMember(acc.isMemberAccount, plan: acc.serverMemberPlan,
                                expired: acc.serverMemberExpired,
                                expiresAt: acc.serverMemberExpiresAt)
                onServerAccountUpdated?(acc)
            }
        } catch {
            // 网络不可用或测试环境校验失败：保持本地 StoreKit 状态，下次刷新再报
        }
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
            let result: Product.PurchaseResult
            if let token = appAccountToken {
                result = try await product.purchase(options: [.appAccountToken(token)])
            } else {
                result = try await product.purchase()
            }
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
