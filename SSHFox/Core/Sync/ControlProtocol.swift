import Foundation
import CryptoKit

enum ControlAction: Codable, Equatable {
    case approve, deny, stop, append(String)
}

struct ControlFrame: Codable, Identifiable {
    var id: UUID { record.taskID }
    var run = UUID()
    var revision = UUID()
    var owner: String
    var active = true
    var mine = true
    var record: RemoteTaskStore.Record
    var step = 0
    var needsResume = true
    var jobs: [JobRecord] = []
    var updatedAt = Date()
    var streaming = ""
    var activity: String?
    var approval: ApprovalRequest?
    var arguments: String?
    var uncertain: String?
    var receipt: String?
    var queued: [String] = []

    var proof: Data? {
        guard let approval, let arguments else { return nil }
        // 用 JSON 数组分隔字段，避免不同字段组合拼接出同一个摘要。
        let fields = [id.uuidString, run.uuidString, revision.uuidString, owner,
                      approval.id, approval.toolName, approval.cwd, arguments]
        guard let data = try? JSONEncoder().encode(fields) else { return nil }
        return Data(SHA256.hash(data: data))
    }

    var outstanding: [ToolCallPayload] {
        let tail = record.messages.reversed().prefix { $0.role == "tool" }
        let answered = Set(tail.compactMap(\.toolCallID))
        return record.messages.dropLast(tail.count).last?.toolCalls?.filter { !answered.contains($0.id) } ?? []
    }

    func encoded(_ pair: ControlPair) throws -> Data {
        guard owner == pair.localID else { throw ControlStore.Failure.invalid }
        return try pair.seal(JSONEncoder().encode(self), context: "checkpoint/1/\(id)/\(revision)")
    }

    static func decode(id: UUID, entry: ControlStore.Entry, pair: ControlPair) throws -> Self {
        let context = "checkpoint/1/\(id)/\(entry.revision)"
        for signer in [pair.peerID, pair.localID] {
            guard let plain = try? pair.open(entry.bytes, context: context, sender: signer) else { continue }
            var frame = try JSONDecoder().decode(Self.self, from: plain)
            guard frame.id == id, frame.revision == entry.revision, frame.owner == signer,
                  frame.jobs.allSatisfy({ $0.taskID == id && JobTools.isValidJobID($0.id) })
            else { throw ControlStore.Failure.invalid }
            try RemoteTaskStore.validate(frame.record, expectedID: id)
            if let approval = frame.approval {
                guard let call = frame.outstanding.first, call.id == approval.id,
                      call.function.name == approval.toolName, call.function.arguments == frame.arguments,
                      approval.cwd == frame.record.workspacePath, frame.uncertain == nil
                else { throw ControlStore.Failure.invalid }
            }
            frame.mine = signer == pair.localID
            frame.active = entry.active
            return frame
        }
        throw ControlStore.Failure.invalid
    }
}

struct ControlLive: Codable {
    var revision: UUID
    var time = Date()
    var text: String
    var activity: String?
    var receipt: String?
}

struct ControlMessage: Codable {
    var id = UUID()
    var issued = Date()
    var task: UUID
    var run: UUID
    var target: String
    var proof: Data?
    var action: ControlAction

    init(frame: ControlFrame, action: ControlAction) {
        task = frame.id
        run = frame.run
        target = frame.owner
        proof = frame.proof
        self.action = action
    }

    func matches(_ frame: ControlFrame, now: Date) -> Bool {
        guard task == frame.id, run == frame.run, target == frame.owner, frame.active,
              (-5...60).contains(now.timeIntervalSince(issued)) else { return false }
        switch action {
        case .approve, .deny: return proof != nil && proof == frame.proof
        case .stop: return true
        case .append(let text):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 8192
        }
    }
}

struct ControlLink {
    let pair: ControlPair
    let store: ControlStore
    let hostID: UUID

    @MainActor static func connect(_ host: SSHHost, app: AppState) async throws -> ControlLink {
        guard !host.isLocal, let current = app.database.host(id: host.id),
              SSHSessionManager.sameEndpoint(current, host),
              let pair = try ControlPair.load(host: current, keychain: app.keychain),
              let secret = app.hostSecret(for: current)
        else { throw ControlStore.Failure.unavailable }
        let ssh = await app.sshSessions.service(for: current, secret: secret)
        return ControlLink(pair: pair, store: ControlStore(ssh: ssh, channel: pair.channel), hostID: host.id)
    }

    @MainActor func check(_ app: AppState) throws {
        guard let host = app.database.host(id: hostID),
              try ControlPair.load(host: host, keychain: app.keychain)?.channel == pair.channel
        else { throw ControlStore.Failure.lost }
    }

    func read(_ id: UUID) async throws -> ControlFrame? {
        guard let entry = try await store.read(id) else { return nil }
        return try ControlFrame.decode(id: id, entry: entry, pair: pair)
    }

    func seal(_ message: ControlMessage) throws -> Data {
        try pair.seal(JSONEncoder().encode(message), context: "command/1/\(message.task)/\(message.run)")
    }

    func open(_ bytes: Data, for frame: ControlFrame) throws -> ControlMessage {
        let data = try pair.open(bytes, context: "command/1/\(frame.id)/\(frame.run)", sender: pair.peerID)
        return try JSONDecoder().decode(ControlMessage.self, from: data)
    }
}
