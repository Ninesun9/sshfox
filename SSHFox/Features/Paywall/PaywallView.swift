import SwiftUI
import StoreKit

/// 付费墙。所有被拦下的入口都弹这一张 sheet,`trigger` 决定把哪一条权益排在最前面。
struct PaywallView: View {
    @EnvironmentObject private var store: PurchaseManager
    @Environment(\.dismiss) private var dismiss

    /// 触发付费墙的功能;从设置页主动打开时为 nil。
    var trigger: ProFeature?

    @State private var selectedID = PurchaseManager.ProductID.lifetime
    @State private var purchasing = false
    @State private var restoring = false
    @State private var message: String?

    /// 订阅类内购必须在购买页附上使用条款与隐私政策链接(App Store 审核 3.1.2)。
    /// 条款用 Apple 标准 EULA;隐私政策需要换成你自己托管的页面再提交审核。
    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    static let privacyURL = URL(string: "https://ninesun.dev/sshfox/privacy")!

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    header
                    features
                    if store.isPro {
                        proBadge
                    } else {
                        plans
                        purchaseButton
                    }
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("SSHFox Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                if store.products.isEmpty { await store.loadProducts() }
            }
        }
    }

    // MARK: - 区块

    private var header: some View {
        VStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            if let trigger {
                Text("「\(trigger.title)」是 Pro 功能")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
            } else {
                Text("解锁 SSHFox Pro")
                    .font(.title3.weight(.semibold))
            }
            Text("AI 任务、审批和 Diff 审查在免费版里一直完整可用。Pro 解锁的是规模和深度使用。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var orderedFeatures: [ProFeature] {
        guard let trigger else { return ProFeature.allCases }
        return [trigger] + ProFeature.allCases.filter { $0 != trigger }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(orderedFeatures) { feature in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: feature.systemImage)
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(feature.title).font(.subheadline.weight(.semibold))
                        Text(feature.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var proBadge: some View {
        Label(store.ownsLifetime ? "你已拥有永久版 Pro" : "你的 Pro 订阅正在生效",
              systemImage: "checkmark.seal.fill")
            .font(.headline)
            .foregroundStyle(Color.accentColor)
            .padding(.vertical, 8)
    }

    @ViewBuilder
    private var plans: some View {
        if store.products.isEmpty {
            VStack(spacing: 8) {
                if let error = store.loadError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                    Button("重试") { Task { await store.loadProducts() } }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, minHeight: 120)
        } else {
            VStack(spacing: 10) {
                if let lifetime = store.lifetime {
                    planRow(lifetime, title: "永久版", subtitle: "一次购买,永久使用", badge: "推荐")
                }
                if let monthly = store.monthly {
                    planRow(monthly, title: "月度订阅", subtitle: "按月自动续订,可随时取消", badge: nil)
                }
            }
        }
    }

    private func planRow(_ product: Product, title: String, subtitle: String, badge: String?) -> some View {
        let selected = selectedID == product.id
        return Button {
            selectedID = product.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).font(.headline).foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text(product.displayPrice).font(.headline).foregroundStyle(.primary)
                    if product.subscription != nil {
                        Text("/ 月").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3),
                            lineWidth: selected ? 2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private var selectedProduct: Product? {
        store.products.first { $0.id == selectedID }
    }

    private var purchaseButton: some View {
        VStack(spacing: 8) {
            Button {
                guard let product = selectedProduct else { return }
                Task { await buy(product) }
            } label: {
                Group {
                    if purchasing {
                        ProgressView().tint(.white)
                    } else {
                        Text(selectedProduct?.subscription != nil ? "订阅" : "购买永久版")
                    }
                }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(selectedProduct == nil || purchasing || restoring)

            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            Button {
                Task { await restore() }
            } label: {
                if restoring { ProgressView() } else { Text("恢复购买") }
            }
            .font(.subheadline)
            .disabled(purchasing || restoring)

            Text("月度订阅会在每个周期结束前 24 小时内自动续订并从你的 Apple 账户扣费,除非你提前在「设置 → Apple 账户 → 订阅」中取消。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)

            HStack(spacing: 16) {
                Link("使用条款", destination: Self.termsURL)
                Link("隐私政策", destination: Self.privacyURL)
            }
            .font(.caption)
        }
    }

    // MARK: - 动作

    private func buy(_ product: Product) async {
        purchasing = true
        message = nil
        defer { purchasing = false }
        do {
            switch try await store.purchase(product) {
            case .success:
                dismiss()
            case .pending:
                message = "购买正在等待批准,批准后会自动解锁。"
            case .cancelled:
                break
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func restore() async {
        restoring = true
        message = nil
        defer { restoring = false }
        do {
            try await store.restore()
            message = store.isPro ? "已恢复 Pro。" : "这个 Apple 账户下没有找到可恢复的购买。"
        } catch {
            message = "恢复失败:\(error.localizedDescription)"
        }
    }
}

/// 入口旁的小标签,提示这是 Pro 功能——点进去再弹付费墙,不让用户在不知情时撞墙。
struct ProTag: View {
    var body: some View {
        Text("PRO")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.15), in: Capsule())
            .foregroundStyle(Color.accentColor)
    }
}
