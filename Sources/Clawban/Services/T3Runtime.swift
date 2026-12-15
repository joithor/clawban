import Foundation

/// Adapter wrapping existing T3 Code services 1:1 behind `AgentRuntime` with zero behavioral change (D1).
struct T3Runtime: AgentRuntime {
    let kind: AgentRuntimeKind = .t3
    let capabilities: RuntimeCapabilities = [.unsettle, .retitle, .steerSend, .waitingRequestForms]

    var isInstalled: Bool { T3Client.isInstalled }

    func start(_ request: AgentStartRequest) async throws -> AgentStartResult {
        guard let projectID = request.t3ProjectID else {
            throw T3Error(message: "Missing T3 project ID.")
        }
        let result = try await T3Client.startThread(
            projectID: projectID,
            title: request.title,
            prompt: request.prompt,
            baseBranch: request.useWorktree ? request.baseBranch : nil,
            branch: request.useWorktree ? request.branch : nil,
            model: request.t3Model
        )
        return AgentStartResult(threadID: result.id, link: result.link, runtime: .t3)
    }

    func snapshot(for agent: CardAgent) async throws -> AgentSnapshot {
        let snap = try await T3ThreadReader.shared.read(threadID: agent.threadID)
        let waiting = T3WaitingRequests.waiting(threadID: agent.threadID)
        let bg = snap.status.isActive ? nil : T3BackgroundWork.label(threadID: agent.threadID)
        return AgentSnapshot(t3: snap, waiting: waiting, backgroundWork: bg)
    }

    func send(to agent: CardAgent, message: String, automated: Bool) async throws {
        try await T3Client.send(threadID: agent.threadID, message: message)
    }

    func settle(agent: CardAgent, settled: Bool, removeWorktree: Bool) async throws {
        try await T3Server.setSettled(settled, threadID: agent.threadID)
    }

    func open(agent: CardAgent) async -> String? {
        if let link = agent.link, !link.isEmpty {
            await MainActor.run { T3Client.open(link: link) }
        }
        return nil
    }
}
