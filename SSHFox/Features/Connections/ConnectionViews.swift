import SwiftUI

struct JumpHostSection: View {
    @Binding var selection: UUID?
    let hostID: UUID
    let hosts: [SSHHost]

    var body: some View {
        Section {
            Picker("跳板机", selection: $selection) {
                Text("直接连接").tag(nil as UUID?)
                if let selection, !hosts.contains(where: { $0.id == selection }) {
                    Text("跳板机已删除").tag(Optional(selection))
                }
                ForEach(hosts.filter { $0.id != hostID && !$0.isLocal }) { host in
                    Text(host.name + (host.hasTrustedHostKey ? "" : "（需先连接）")).tag(Optional(host.id))
                }
            }
        } footer: {
            Text("通过已保存的服务器连接内网主机。请先连接跳板机并核对指纹，跳板机也可以有自己的上游。")
        }
    }
}

struct ForwardView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var manager: PortForwards
    let hostID: UUID
    @State private var reverse = false
    @State private var listen = ""
    @State private var destination = "127.0.0.1"
    @State private var port = ""

    private var draft: ForwardRule {
        ForwardRule(hostID: hostID, reverse: reverse, listenPort: Int(listen) ?? 0,
            destination: reverse ? "127.0.0.1" : destination.trimmingCharacters(in: .whitespacesAndNewlines),
            targetPort: Int(port) ?? 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("端口转发", systemImage: "arrow.left.arrow.right").font(.headline)
                Spacer()
                Button("完成") { dismiss() }
            }.padding()
            Divider()
            Form {
                Section("已保存的规则") {
                    let rules = manager.rules.filter { $0.hostID == hostID }
                    if rules.isEmpty { Text("暂无规则").foregroundStyle(.secondary) }
                    ForEach(rules) { rule in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(rule.reverse ? "远程 → 本机" : "本机 → 远程").font(.subheadline.bold())
                            Text("127.0.0.1:\(rule.listenPort) → \(rule.destination):\(rule.targetPort)")
                                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            Text(manager.states[rule.id] ?? "已停止").font(.caption).foregroundStyle(.secondary)
                            HStack {
                                if manager.active(rule) {
                                    Button("停止") { manager.stop(rule) }
                                } else {
                                    Button("启动") { manager.start(rule, app: app) }
                                    Spacer()
                                    Button("删除", role: .destructive) { manager.remove(rule) }
                                }
                            }.buttonStyle(.borderless)
                        }.padding(.vertical, 4)
                    }
                }
                Section {
                    Picker("方向", selection: $reverse) {
                        Text("本地转发").tag(false)
                        Text("远程转发").tag(true)
                    }.pickerStyle(.segmented)
                    TextField(reverse ? "远程监听端口" : "本机监听端口", text: $listen)
                    if !reverse { TextField("目标地址（从服务器访问）", text: $destination) }
                    TextField(reverse ? "本机服务端口" : "目标端口", text: $port)
                    Button("保存规则") {
                        manager.add(draft)
                        listen = ""
                        port = ""
                    }.disabled(!draft.valid)
                } header: { Text("添加规则") } footer: {
                    Text(reverse
                        ? "远程转发会让服务器上的用户访问本机服务。请求监听 127.0.0.1，服务器的 GatewayPorts 设置可能扩大监听范围。只在可信服务器启用。"
                        : "只监听本机 127.0.0.1，目标地址由服务器解析。关闭面板后继续运行，设备休眠或 App 进入后台时可能断开。")
                }
            }.formStyle(.grouped)
        }
    }
}
