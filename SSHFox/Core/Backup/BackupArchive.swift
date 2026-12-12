import Foundation

/// 备份里装的东西。
///
/// **不含**任务与对话转录:那里面有用户的源码、命令输出,设置页承诺过「任务记录只保存在本机」,
/// 备份文件又是一个会被转发、存网盘的东西。换设备要的是「我的服务器和配置回来了」,不是聊天记录。
///
/// 加字段只能加 Optional(同 AGENTS.md 硬约束 2):老备份文件要能被新版本读进来。
struct BackupPayload: Codable, Equatable {
    var schemaVersion: Int = 1
    var createdAt: Date = Date()
    var hosts: [SSHHost] = []
    /// hostID(uuidString) → 密码或私钥原文。导出时没勾「包含凭据」则为空。
    var hostSecrets: [String: String] = [:]
    var workspaces: [Workspace] = []
    var modelConfigs: [ModelConfiguration] = []
    /// configID(uuidString) → API Key。
    var modelAPIKeys: [String: String] = [:]
    var localSkills: [LocalSkill] = []

    var includesSecrets: Bool { !hostSecrets.isEmpty || !modelAPIKeys.isEmpty }
}

/// 导入前给用户看的摘要。数字要具体:「会覆盖 2 台同一份记录的服务器」比「可能覆盖数据」有用。
struct BackupImportPreview: Equatable {
    var createdAt: Date
    var hostCount: Int
    var hostsOverwritten: Int
    var workspaceCount: Int
    var modelCount: Int
    var skillCount: Int
    var hostSecretCount: Int
    var modelKeyCount: Int
}

enum BackupArchive {
    // MARK: - 编解码(纯函数)

    /// 日期用 JSONEncoder 默认的数值格式,与本机数据库一致、且不丢精度
    /// (ISO 8601 会截掉秒以下,恢复出来的时间戳和原来对不上)。
    static func encode(_ payload: BackupPayload) throws -> Data {
        try JSONEncoder().encode(payload)
    }

    static func decode(_ data: Data) throws -> BackupPayload {
        do {
            return try JSONDecoder().decode(BackupPayload.self, from: data)
        } catch {
            throw BackupCrypto.Failure.wrongPasswordOrDamaged
        }
    }

    /// 解密 + 解码一步到位。PBKDF2 要算半秒,调用方应放在后台线程。
    static func open(_ fileData: Data, password: String) throws -> BackupPayload {
        try decode(BackupCrypto.decrypt(fileData, password: password))
    }

    static func seal(_ payload: BackupPayload, password: String) throws -> Data {
        try BackupCrypto.encrypt(encode(payload), password: password)
    }

    /// 备份文件名:带日期,方便用户在「文件」里分辨。
    static func suggestedFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "SSHFox-备份-\(formatter.string(from: date)).sshfoxbackup"
    }

    // MARK: - 采集 / 预览 / 写回(碰数据库与 Keychain)

    @MainActor
    static func makePayload(from appState: AppState, includeSecrets: Bool) -> BackupPayload {
        let db = appState.database
        var payload = BackupPayload(
            hosts: db.hosts,
            workspaces: db.workspaces,
            modelConfigs: db.modelConfigs.filter { $0.localCLI == nil },
            localSkills: db.localSkills
        )
        guard includeSecrets else { return payload }
        for host in db.hosts {
            if let secret = appState.hostSecret(for: host), !secret.isEmpty {
                payload.hostSecrets[host.id.uuidString] = secret
            }
        }
        for config in db.modelConfigs where config.localCLI == nil {
            if let key = appState.modelAPIKey(for: config), !key.isEmpty {
                payload.modelAPIKeys[config.id.uuidString] = key
            }
        }
        return payload
    }

    @MainActor
    static func preview(_ payload: BackupPayload, against db: AppDatabase) -> BackupImportPreview {
        let existing = Set(db.hosts.map(\.id))
        return BackupImportPreview(
            createdAt: payload.createdAt,
            hostCount: payload.hosts.count,
            hostsOverwritten: payload.hosts.filter { existing.contains($0.id) }.count,
            workspaceCount: payload.workspaces.count,
            modelCount: payload.modelConfigs.count,
            skillCount: payload.localSkills.count,
            hostSecretCount: payload.hostSecrets.count,
            modelKeyCount: payload.modelAPIKeys.count
        )
    }

    static func sameEndpoint(_ old: SSHHost, _ new: SSHHost) -> Bool {
        old.jumpHostID == new.jumpHostID && old.hostname == new.hostname && old.port == new.port && old.username == new.username
            && old.authMethod == new.authMethod
            && Set(old.trustedPublicKeys) == Set(new.trustedPublicKeys)
            && Set(old.displayFingerprints) == Set(new.displayFingerprints)
    }

    static func sameEndpoint(_ old: ModelConfiguration, _ new: ModelConfiguration) -> Bool {
        old.baseURL == new.baseURL
    }

    /// 把备份合并进本机。
    ///
    /// 语义是**按 id 合并**,不是整库替换:本机有、备份里没有的东西原样保留。
    /// 同一个 id 两边都有时以备份为准——用户主动选了这份备份来恢复。
    ///
    /// 返回凭据缺失或写入失败而跳过的条目数。失败必须如实告诉用户(同 `KeychainStore.save` 的约定),
    /// 否则要到下次连接才发现「缺少凭据」。
    @MainActor
    @discardableResult
    static func apply(_ payload: BackupPayload, to appState: AppState) -> Int {
        let db = appState.database
        var keychainFailures = 0

        var skippedHosts = Set<UUID>()
        for host in payload.hosts where !host.isLocal {
            // 先确认新凭据可用，避免写入失败后新端点沿用旧密码。
            if let secret = payload.hostSecrets[host.id.uuidString], !secret.isEmpty {
                guard appState.setHostSecret(secret, for: host) else {
                    skippedHosts.insert(host.id)
                    continue
                }
            } else if let old = db.host(id: host.id) {
                guard sameEndpoint(old, host) else {
                    skippedHosts.insert(host.id)
                    continue
                }
                appState.invalidateSSHSession(hostID: host.id)
            } else if appState.hostSecret(for: host) != nil {
                skippedHosts.insert(host.id)
                continue
            }
            db.upsertHost(host)
        }
        keychainFailures += skippedHosts.count

        // 工作区必须挂在存在的主机上,孤儿工作区在任何页面都看不到也删不掉。
        // 用 agentHosts:Mac 上挂在「本机」的工作区也要恢复;iPhone 上没有本机,照样按孤儿丢弃。
        let hostIDs = Set(db.agentHosts.map(\.id))
        for workspace in payload.workspaces where hostIDs.contains(workspace.hostID) && !skippedHosts.contains(workspace.hostID) {
            db.upsertWorkspace(workspace)
        }

        // 默认模型:本机已经有模型时不抢默认位——用户在这台设备上的选择优先。
        // 同 id 的配置沿用本机的默认标记。
        let localHadModels = !db.modelConfigs.isEmpty
        for var config in payload.modelConfigs where config.localCLI == nil {
            if localHadModels {
                config.isDefault = db.modelConfigs.first(where: { $0.id == config.id })?.isDefault ?? false
            }
            if let key = payload.modelAPIKeys[config.id.uuidString], !key.isEmpty {
                guard appState.setModelAPIKey(key, for: config) else {
                    keychainFailures += 1
                    continue
                }
            } else if let old = db.modelConfigs.first(where: { $0.id == config.id }) {
                guard sameEndpoint(old, config) else {
                    keychainFailures += 1
                    continue
                }
            } else if appState.modelAPIKey(for: config) != nil {
                keychainFailures += 1
                continue
            }
            db.upsertModelConfig(config)
        }

        for skill in payload.localSkills {
            db.upsertLocalSkill(skill)
        }
        return keychainFailures
    }
}
