import SwiftUI

/// 主机编辑页里的「公共文件夹」一节,iPhone 与 Mac 的主机编辑页共用。
///
/// 绑定的是 `SSHHost.sharedFolderPath` 的原始存储值:nil / 空串 = 关闭(默认),否则是路径。
/// 开关和输入框各自持有本地状态再合成写回——直接把输入框绑到存储值的话,
/// 用户删光文字准备重打时开关会跟着跳成「关闭」,输入框随之消失。
struct SharedFolderSettingsSection: View {
    @Binding var stored: String?
    @State private var enabled: Bool
    @State private var text: String

    init(stored: Binding<String?>) {
        _stored = stored
        let value = stored.wrappedValue
        _enabled = State(initialValue: value?.isEmpty == false)
        _text = State(initialValue: (value?.isEmpty == false ? value : nil) ?? SharedFolder.defaultPath)
    }

    /// 保存前调用方用来拦截非法值。
    static func problem(in stored: String?) -> String? {
        guard let stored, !stored.isEmpty else { return nil }
        return SharedFolder.validate(stored) == nil
            ? "公共文件夹路径无效:必须以 / 或 ~/ 开头,不能是根目录、家目录、系统目录本身或敏感目录,"
                + "不能放在 .sshfox / .git 里,也不能含 ..。"
            : nil
    }

    var body: some View {
        Section {
            Toggle(isOn: $enabled) {
                Label("公共文件夹", systemImage: "tray.full")
            }
            if enabled {
                TextField(SharedFolder.defaultPath, text: $text)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if let problem = Self.problem(in: text.isEmpty ? SharedFolder.defaultPath : text) {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                }
            }
        } footer: {
            Text("开启后,这台服务器上的所有任务都能用 @shared/文件名 读写这个目录,方便在对话之间、在你和 AI 之间传文件。AI 读取不需要你批准,写入需要;敏感文件(.env、私钥)照样读不到。第一次打开时会以仅自己可读写(700)的权限创建。")
        }
        .onChange(of: enabled) { _ in sync() }
        .onChange(of: text) { _ in sync() }
    }

    private func sync() {
        guard enabled else {
            stored = nil
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 开着却没填,按预填的默认位置存——nil 已经表示关闭,不能再拿它表示「默认」。
        stored = trimmed.isEmpty ? SharedFolder.defaultPath : trimmed
    }
}
