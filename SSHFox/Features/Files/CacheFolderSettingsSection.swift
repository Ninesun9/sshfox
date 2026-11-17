import SwiftUI

/// 主机编辑页里的「缓存文件夹」一节,iPhone 与 Mac 的主机编辑页共用。
///
/// 绑定的是 `SSHHost.sharedFolderPath` 的原始存储值:nil / 空串 = 默认位置。
struct CacheFolderSettingsSection: View {
    @Binding var stored: String?

    /// 保存前调用方用来拦截非法值。
    static func problem(in stored: String?) -> String? {
        let trimmed = (stored ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return CacheFolder.validate(trimmed) == nil
            ? "缓存文件夹路径无效:必须以 / 或 ~/ 开头,不能是根目录、家目录、系统目录本身或敏感目录,"
                + "不能放在 .sshfox / .git 里,也不能含 ..。"
            : nil
    }

    var body: some View {
        Section {
            LabeledContent {
                TextField(CacheFolder.defaultPath, text: Binding(
                    get: { stored ?? "" },
                    set: { stored = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                ))
                .font(.body.monospaced())
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            } label: {
                Label("缓存文件夹", systemImage: "tray.full")
            }
            if let problem = Self.problem(in: stored) {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(Color.caution)
            }
        } footer: {
            Text("服务器之间收发文件的落脚点,留空用默认位置 \(CacheFolder.defaultPath)。用到时才会以仅自己可读写(700)的权限创建。AI 不会自动读取这里的文件。")
        }
    }
}
