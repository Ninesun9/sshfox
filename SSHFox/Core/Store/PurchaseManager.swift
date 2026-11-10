import Foundation
import StoreKit

/// StoreKit 2 内购:月订阅 + 永久买断,二者任一有效即为 Pro。
///
/// 没有自建后端,凭证校验完全交给 StoreKit 的本地 JWS 验证(`VerificationResult.verified`)。
/// 未通过验证的交易一律当作不存在,不能因为"反正是本地"就放行。
@MainActor
final class PurchaseManager: ObservableObject {
    enum ProductID {
        static let monthly = "dev.ninesun.SSHFox.pro.monthly"
        static let lifetime = "dev.ninesun.SSHFox.pro.lifetime"
        static let all = [monthly, lifetime]
    }

    enum PurchaseOutcome {
        case success
        case pending
        case cancelled
    }

    @Published private(set) var products: [Product] = []
    /// StoreKit 实际给出的权益。**不要直接读它做门槛判断**,读 `isPro`。
    @Published private(set) var storeIsPro: Bool

#if DEBUG
    /// Debug 版把 Pro 全部放行。
    ///
    /// 为什么需要这个:自己编译到真机上装的 Debug 版没有任何 StoreKit 权益——
    /// `StoreKit/SSHFox.storekit` 那份本地配置只在**从 Xcode 启动**时生效,
    /// 从桌面图标点开就失效了。结果是自己试用自己的 App 会被付费墙挡在门外。
    ///
    /// 默认打开:日常自测被拦住的频率远高于测付费墙的频率。
    /// 要验证付费墙(见 docs/RELEASE_TESTING.md 第 15 节)就到设置页把它关掉。
    ///
    /// Release 构建里这段代码根本不存在,`isPro` 直接等于 `storeIsPro`。
    @Published var debugUnlocksPro: Bool {
        didSet { UserDefaults.standard.set(debugUnlocksPro, forKey: Self.debugOverrideKey) }
    }
    private static let debugOverrideKey = "sshfox.store.debugUnlocksPro"
#endif

    /// 门槛判断唯一应该读的入口。
    var isPro: Bool {
#if os(macOS)
        // Mac 版(SSHFoxMac)目前没有内购商品,也没有付费墙界面:先不设门槛。
        // 上架前要决定 Mac 版怎么收费,届时改这一处即可(门槛判断都读 `isPro`)。
        return true
#else
#if DEBUG
        if debugUnlocksPro { return true }
#endif
        return storeIsPro
#endif
    }
    /// 已拥有永久版。用来在付费墙上隐藏"再买一次"的选项,也让设置页显示对的文案。
    @Published private(set) var ownsLifetime = false
    @Published private(set) var loadError: String?

    /// 冷启动先用上次的结果,避免 `currentEntitlements` 回来之前的一瞬间把 Pro 用户当免费用户拦下。
    /// 这只是显示用的缓存——真正的判断每次启动都会被 `refreshEntitlements` 覆盖。
    private static let cacheKey = "sshfox.store.isProCache"
    private var updatesTask: Task<Void, Never>?

    init() {
        storeIsPro = UserDefaults.standard.bool(forKey: Self.cacheKey)
#if DEBUG
        // 没存过时默认 true:装上就能用,不用先去设置里找开关。
        debugUnlocksPro = UserDefaults.standard.object(forKey: Self.debugOverrideKey) as? Bool ?? true
#endif
        // 其他设备购买、家人共享、退款、续订都从这里进来。必须在启动时就开始监听,
        // 否则 App 在前台期间完成的交易(比如 Ask to Buy 被批准)会被漏掉。
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                if case .verified(let transaction) = result {
                    await transaction.finish()
                }
                await self.refreshEntitlements()
            }
        }
        Task {
            await refreshEntitlements()
            await loadProducts()
        }
    }

    deinit { updatesTask?.cancel() }

    var monthly: Product? { products.first { $0.id == ProductID.monthly } }
    var lifetime: Product? { products.first { $0.id == ProductID.lifetime } }

    func loadProducts() async {
        do {
            let loaded = try await Product.products(for: ProductID.all)
            // 月订阅在前、永久在后,和付费墙的展示顺序一致。
            products = loaded.sorted { $0.price < $1.price }
            loadError = loaded.isEmpty ? "暂时无法获取价格,请稍后再试。" : nil
        } catch {
            loadError = "暂时无法获取价格:\(error.localizedDescription)"
        }
    }

    func purchase(_ product: Product) async throws -> PurchaseOutcome {
        let result = try await product.purchase()
        switch result {
        case .success(let verification):
            guard case .verified(let transaction) = verification else {
                throw StoreError.failedVerification
            }
            await transaction.finish()
            await refreshEntitlements()
            return .success
        case .pending:
            // Ask to Buy / 需要额外验证:结果稍后经 Transaction.updates 送达。
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    /// 恢复购买。App Store 审核要求付费墙上必须有这个入口。
    func restore() async throws {
        try await AppStore.sync()
        await refreshEntitlements()
    }

    func refreshEntitlements() async {
        var pro = false
        var lifetimeOwned = false
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  transaction.revocationDate == nil,
                  ProductID.all.contains(transaction.productID)
            else { continue }
            if let expiration = transaction.expirationDate, expiration < Date() { continue }
            pro = true
            if transaction.productID == ProductID.lifetime { lifetimeOwned = true }
        }
        storeIsPro = pro
        ownsLifetime = lifetimeOwned
        UserDefaults.standard.set(pro, forKey: Self.cacheKey)
    }

    enum StoreError: LocalizedError {
        case failedVerification

        var errorDescription: String? {
            switch self {
            case .failedVerification: return "购买凭证校验失败,未完成解锁。"
            }
        }
    }
}
