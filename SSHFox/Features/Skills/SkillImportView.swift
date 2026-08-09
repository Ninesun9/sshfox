import SwiftUI

/// 从链接导入 Skill:粘贴 → 抓取/AI 解析 → 预览确认 → 入库。
///
/// 保存前必须人工确认(第三方内容不做静默安装);保存后带 sourceURL,
/// 注入 prompt 时按第三方内容加围栏。
struct SkillImportView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    private enum Phase: Equatable {
        case input
        case working(String)
        case preview
        case failed(String)
    }

    @State private var link: String = ""
    @State private var phase: Phase = .input
    @State private var candidates: [SkillImporter.Candidate] = []
    @State private var selected: Set<String> = []
    @State private var distillNote: String?

    var body: some View {
        Form {
            switch phase {
            case .input, .failed:
                inputSection
                if case .failed(let message) = phase {
                    Section {
                        Label(message, systemImage: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

            case .working(let status):
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(status).font(.callout)
                    }
                }

            case .preview:
                previewSections
            }
        }
        .keyboardDismissBar()
        .navigationTitle("从链接导入")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            if phase == .preview {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存 \(selected.count) 个") { saveSelected() }
                        .disabled(selected.isEmpty)
                }
            }
        }
    }

    // MARK: - 输入

    private var inputSection: some View {
        Section {
            TextField(
                "GitHub 仓库 / 目录 / SKILL.md 链接",
                text: $link, axis: .vertical
            )
            .lineLimit(2...4)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)

            Button {
                Task { await runImport() }
            } label: {
                Label("解析并导入", systemImage: "square.and.arrow.down")
            }
            .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
        } footer: {
            Text("""
            支持:GitHub 仓库(自动查找其中全部 SKILL.md)、仓库子目录、单个 \
            SKILL.md 链接。仓库里没有 SKILL.md 时,会把 README 交给你配置的模型\
            自动整理成 skill。出于安全考虑不抓取 GitHub 之外的网站;导入内容属于\
            第三方,保存前请过目。
            """)
        }
    }

    // MARK: - 预览

    @ViewBuilder
    private var previewSections: some View {
        if let distillNote {
            Section {
                Label(distillNote, systemImage: "wand.and.stars")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        Section {
            ForEach(candidates) { candidate in
                CandidateRow(
                    candidate: candidate,
                    isOn: bindingFor(candidate.id)
                )
            }
        } header: {
            Text("找到 \(candidates.count) 个 Skill")
        } footer: {
            Text("保存后可在 Skill 库里编辑;来源链接会一并记录。带 ✨ 标记的由 AI 从原文整理而来,请重点检查。")
        }
        Section {
            Button("重新输入链接") {
                phase = .input
                candidates = []
                selected = []
            }
        }
    }

    private func bindingFor(_ id: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(id) },
            set: { on in
                if on { selected.insert(id) } else { selected.remove(id) }
            }
        )
    }

    // MARK: - 导入流程

    private func runImport() async {
        guard let source = SkillImporter.parseLink(link) else {
            phase = .failed("无法识别这个链接。")
            return
        }
        phase = .working("正在抓取内容…")
        distillNote = nil
        do {
            let (ready, needsDistill) = try await SkillImporter.discover(from: source)
            var results = ready

            if !needsDistill.isEmpty {
                guard let provider = makeProvider() else {
                    phase = .failed("内容需要 AI 整理,但还没有配置模型。请先到「设置」添加模型 API。")
                    return
                }
                for (index, item) in needsDistill.enumerated() {
                    phase = .working("AI 正在整理 \(item.displayPath)(\(index + 1)/\(needsDistill.count))…")
                    let candidate = try await SkillImporter.distill(
                        displayPath: item.displayPath,
                        sourceURL: item.sourceURL,
                        text: item.text,
                        provider: provider
                    )
                    results.append(candidate)
                }
                distillNote = "部分内容没有标准 SKILL.md,已由模型「\(appState.database.defaultModelConfig?.name ?? "?")」整理。"
            }

            guard !results.isEmpty else {
                phase = .failed("没有找到可导入的 skill。")
                return
            }
            candidates = results
            selected = Set(results.map(\.id))
            phase = .preview
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func makeProvider() -> ModelProvider? {
        guard let config = appState.database.defaultModelConfig,
              let apiKey = appState.modelAPIKey(for: config), !apiKey.isEmpty
        else { return nil }
        return OpenAICompatibleProvider(config: config, apiKey: apiKey)
    }

    private func saveSelected() {
        for candidate in candidates where selected.contains(candidate.id) {
            db.upsertLocalSkill(LocalSkill(
                name: candidate.name,
                summary: candidate.summary,
                body: candidate.body,
                enabledByDefault: false,
                sourceURL: candidate.sourceURL
            ))
        }
        dismiss()
    }
}

// MARK: - 候选行

private struct CandidateRow: View {
    let candidate: SkillImporter.Candidate
    @Binding var isOn: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $isOn) {
                HStack(spacing: 6) {
                    Text(candidate.name).font(.headline)
                    if candidate.distilled {
                        Image(systemName: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.purple)
                    }
                }
            }
            if !candidate.summary.isEmpty {
                Text(candidate.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text(candidate.displayPath)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)

            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                Text(expanded ? "收起正文" : "查看正文(\(candidate.body.count) 字)")
                    .font(.caption)
            }
            if expanded {
                ScrollView {
                    Text(candidate.body)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 240)
                .padding(8)
                .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.vertical, 2)
    }
}
