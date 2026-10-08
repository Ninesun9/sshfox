import Foundation

/// 付费墙卡在哪里——所有门槛集中在这一个文件里。
///
/// 原则:免费版必须能走完「连接 → 描述任务 → AI 改代码 → 批准 → 看 Diff」整个闭环。
/// BYOK 意味着免费用户几乎零成本,没理由卡核心体验;付费墙只卡「规模」与「深度使用」。
/// 所以 Diff、审批、所有模型供应商、Face ID 这些**永远免费**,不要往这里加。
///
/// 已经超出免费额度的老数据不删不锁:门槛只拦「新增」,不拦「使用已有的」。
enum ProFeature: String, Identifiable, CaseIterable {
    /// 第二台及以后的服务器。付费转化最自然的时刻:能用到第二台的人就是重度用户。
    case multipleHosts
    /// 超过免费额度的工作区。
    case moreWorkspaces
    /// 后台 Job(`start_background_job` 一族工具)。
    case backgroundJobs
    /// 从链接导入 Skill。手动新建仍然免费。
    case skillImport

    var id: String { rawValue }

    var title: String {
        switch self {
        case .multipleHosts: return "无限服务器"
        case .moreWorkspaces: return "无限工作区"
        case .backgroundJobs: return "后台 Job"
        case .skillImport: return "从链接导入 Skills"
        }
    }

    var detail: String {
        switch self {
        case .multipleHosts:
            return "免费版可添加 \(Entitlements.freeHostLimit) 台。家里的 Mac mini 和云服务器一起管。"
        case .moreWorkspaces:
            return "免费版可建 \(Entitlements.freeWorkspaceLimit) 个工作区。"
        case .backgroundJobs:
            return "测试、构建、依赖安装在服务器后台跑,手机断开也不中断。"
        case .skillImport:
            return "一键导入 GitHub 仓库或 SKILL.md。"
        }
    }

    var systemImage: String {
        switch self {
        case .multipleHosts: return "server.rack"
        case .moreWorkspaces: return "folder.badge.plus"
        case .backgroundJobs: return "clock.arrow.circlepath"
        case .skillImport: return "link.badge.plus"
        }
    }
}

enum Entitlements {
    static let freeHostLimit = 1
    static let freeWorkspaceLimit = 3

    /// 能否再添加一台服务器。纯函数,便于单元测试。
    static func canAddHost(isPro: Bool, currentCount: Int) -> Bool {
        isPro || currentCount < freeHostLimit
    }

    static func canAddWorkspace(isPro: Bool, currentCount: Int) -> Bool {
        isPro || currentCount < freeWorkspaceLimit
    }
}
