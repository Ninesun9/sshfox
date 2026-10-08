import SwiftUI

/// Skill 库主页。第二页,也是这个库唯一的入口——设置里那条重复入口已经删掉,
/// 一个对象只有一个家(两个入口意味着两条独立导航栈,状态互相不可预期)。
struct SkillListView: View {
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var store: PurchaseManager
    @State private var paywall: ProFeature?
    @State private var editing: LocalSkill?
    @State private var showingAdd = false
    @State private var showingImport = false

    var body: some View {
        List {
            // 导入放最上面:这是最常见的获取途径,也是用户要求的"显眼入口"。
            Section {
                Button {
                    if store.isPro {
                        showingImport = true
                    } else {
                        paywall = .skillImport
                    }
                } label: {
                    HStack {
                        Label("从链接导入(GitHub 仓库 / SKILL.md)", systemImage: "link.badge.plus")
                        if !store.isPro {
                            Spacer()
                            ProTag()
                        }
                    }
                }
                Button {
                    showingAdd = true
                } label: {
                    Label("手动新建", systemImage: "square.and.pencil")
                }
            } footer: {
                Text("支持 GitHub 仓库或单个 SKILL.md 链接。")
            }

            Section {
                ForEach(db.localSkills.sorted(by: { $0.updatedAt > $1.updatedAt })) { skill in
                    Button {
                        editing = skill
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(skill.name)
                                    .foregroundStyle(.primary)
                                    .font(.headline)
                                Spacer()
                                if skill.isImported {
                                    Text("导入")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.15), in: Capsule())
                                }
                                if skill.enabledByDefault {
                                    Text("默认")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                }
                            }
                            if !skill.summary.isEmpty {
                                Text(skill.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            if let source = skill.sourceURL {
                                Text(source)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Text(SkillRef.local(skill.id).stableKey)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .onDelete { indexSet in
                    let sorted = db.localSkills.sorted(by: { $0.updatedAt > $1.updatedAt })
                    for index in indexSet {
                        db.deleteLocalSkill(sorted[index])
                    }
                }

            } header: {
                Text("本机 Skills")
            } footer: {
                Text("所有工作区可用。标记为「默认」的会自动加入新任务。")
            }

            Section("约定路径(远端)") {
                ForEach(SkillCatalog.discoveryRoots, id: \.self) { root in
                    Text("\(root)/**/SKILL.md")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Skills")
        .sheet(isPresented: $showingAdd) {
            NavigationStack {
                SkillEditView(skill: nil)
            }
        }
        .sheet(item: $editing) { skill in
            NavigationStack {
                SkillEditView(skill: skill)
            }
        }
        .sheet(isPresented: $showingImport) {
            NavigationStack {
                SkillImportView()
            }
        }
        .sheet(item: $paywall) { PaywallView(trigger: $0) }
    }
}

// MARK: - 编辑

struct SkillEditView: View {
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var summary: String
    @State private var bodyText: String
    @State private var enabledByDefault: Bool
    @State private var importText: String = ""

    private let existing: LocalSkill?

    init(skill: LocalSkill?) {
        self.existing = skill
        _name = State(initialValue: skill?.name ?? "")
        _summary = State(initialValue: skill?.summary ?? "")
        _bodyText = State(initialValue: skill?.body ?? "")
        _enabledByDefault = State(initialValue: skill?.enabledByDefault ?? false)
    }

    var body: some View {
        Form {
            Section("基本信息") {
                TextField("名称", text: $name)
                TextField("摘要(列表与匹配用)", text: $summary, axis: .vertical)
                    .lineLimit(2...4)
                Toggle("新建任务时默认启用", isOn: $enabledByDefault)
            }

            Section {
                TextEditor(text: $bodyText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 220)
            } header: {
                Text("正文")
            }

            Section {
                TextField("粘贴 SKILL.md 全文后点解析", text: $importText, axis: .vertical)
                    .lineLimit(3...8)
                    .font(.system(.caption, design: .monospaced))
                Button("从粘贴内容解析 frontmatter") {
                    applyImport()
                }
                .disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("导入")
            } footer: {
                Text("会自动识别 frontmatter 里的 name 与 description。")
            }
        }
        .keyboardDismissBar()
        .navigationTitle(existing == nil ? "新建 Skill" : "编辑 Skill")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                              || bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func applyImport() {
        let parsed = SkillParser.parse(importText)
        if let n = parsed.name, !n.isEmpty { name = n }
        if let s = parsed.summary, !s.isEmpty { summary = s }
        if !parsed.body.isEmpty { bodyText = parsed.body }
        importText = ""
    }

    private func save() {
        var skill = existing ?? LocalSkill(name: "", summary: "", body: "")
        skill.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        skill.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        skill.body = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        skill.enabledByDefault = enabledByDefault
        db.upsertLocalSkill(skill)
        dismiss()
    }
}
