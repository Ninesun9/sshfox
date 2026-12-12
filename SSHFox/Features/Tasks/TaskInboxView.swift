import SwiftUI

/// 任务页输入栏上方的收件箱:别的任务写来的、还没处理的信(docs/CONTROL_PLANE.md §6)。
///
/// 没有信时不占任何高度。一次只展开一封,先来先处理;「交给 AI」把正文作为一条消息发进对话,
/// 「忽略」只是收起,不通知发信方。
struct TaskInboxView: View {
    @EnvironmentObject private var db: AppDatabase
    let taskID: UUID
    /// 任务在跑或等审批时不能交给 AI(那条消息会被丢掉),按钮禁用。
    let isBusy: Bool
    let deliver: (TaskMail) -> Void

    @State private var expanded = false

    var body: some View {
        let pending = db.pendingMails(for: taskID)
        if let mail = pending.first {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.snappy) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "envelope.badge")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mail.subject)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(expanded ? nil : 1)
                            Text("来自 \(mail.fromLabel)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if pending.count > 1 {
                            Text("还有 \(pending.count - 1) 封")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: expanded ? "chevron.down" : "chevron.up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(mail.body)
                                .font(.callout)
                                .textSelection(.enabled)
                            if !mail.attachments.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("附件(已复制到本工作区)")
                                        .font(.caption.weight(.medium))
                                    ForEach(mail.attachments, id: \.self) { path in
                                        Label(path, systemImage: "paperclip")
                                            .font(.caption.monospaced())
                                            .lineLimit(1)
                                    }
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                }

                if db.tasks.first(where: { $0.id == taskID })?.mailAutoDeliver == true,
                   let reason = MailAutomation.holdReason(mail, history: db.mails, now: Date()) {
                    Label(reason, systemImage: "pause.circle")
                        .font(.caption2)
                        .foregroundStyle(Color.caution)
                }

                HStack(spacing: 10) {
                    Button {
                        expanded = false
                        deliver(mail)
                    } label: {
                        Label("交给 AI", systemImage: "paperplane")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy)
                    Button("忽略") {
                        expanded = false
                        db.markMailHandled(mail.id, dismissed: true)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    if isBusy {
                        Text("任务在进行中,结束后再交")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption.weight(.medium))
                .controlSize(.small)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.08))
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

/// 本任务的邮件自动化开关(标题菜单「任务邮件…」)。两项默认都关。
///
/// 开关直接写数据库,不经 runtime:自动批准在每次写信时现查(`MailBridge.autoApprove`),
/// 自动处理在每封信到达时现查,改完立即生效,不用重建 runtime、不打断在跑的任务。
struct TaskMailSettingsView: View {
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    let taskID: UUID

    private var task: TaskRecord? { db.tasks.first { $0.id == taskID } }

    private func binding(_ keyPath: WritableKeyPath<TaskRecord, Bool?>) -> Binding<Bool> {
        Binding(
            get: { task?[keyPath: keyPath] ?? false },
            set: { value in db.updateTask(taskID) { $0[keyPath: keyPath] = value } }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("自动处理收到的信", isOn: binding(\.mailAutoDeliver))
            } footer: {
                Text("别的任务写来的信不再等你点「交给 AI」,直接发进这个对话;任务在跑时等这一轮结束再交。同一串信最多自动往来 \(MailAutomation.maxAutoHops) 轮,每小时最多自动处理 \(MailAutomation.maxAutoPerHour) 封,超出的照常留在收件箱、通知你。")
            }
            Section {
                Toggle("自动批准写信", isOn: binding(\.mailAutoApprove))
            } footer: {
                Text("这个任务的 AI 写信(含附件)不再弹出审批卡片。信的全文仍留在对话记录里。其他操作——改文件、跑命令——照常需要你批准。")
            }
            if task?.mailAutoDeliver == true, task?.mailAutoApprove == true {
                Section {
                    Label("两项都开着时,这个任务可以在你不看的时候与别的任务来回通信。", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Color.caution)
                }
            }
        }
        .navigationTitle("任务邮件")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }
}
