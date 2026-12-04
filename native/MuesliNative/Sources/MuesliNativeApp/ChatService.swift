import Foundation
import MuesliCore

extension MuesliController {
    @MainActor func startChatService() {
        guard chatSocketServer == nil, let executable = Bundle.main.executableURL else { return }
        let cli = executable.deletingLastPathComponent().appendingPathComponent("muesli-cli")
        guard let requirement = AutoTypeService.helperRequirement(cli) else { return }
        let path = AppIdentity.supportDirectoryURL.appendingPathComponent("chat-v1.sock").path
        do {
            try FileManager.default.createDirectory(at: AppIdentity.supportDirectoryURL, withIntermediateDirectories: true)
            chatSocketServer = try AutoTypeSocketServer(path: path, peerRequirement: requirement) { [weak self] object in
                do {
                    let request = try JSONDecoder().decode(ChatServiceRequest.self, from: JSONSerialization.data(withJSONObject: object))
                    guard let self else { throw CancellationError() }
                    let status = try await self.handleChatRequest(request)
                    return ["status": try JSONSerialization.jsonObject(with: JSONEncoder().encode(status))]
                } catch {
                    return ["error": error.localizedDescription]
                }
            }
        } catch { fputs("[chat] Could not start local CLI service.\n", stderr) }
    }

    @MainActor private func handleChatRequest(_ request: ChatServiceRequest) async throws -> ChatTurnStatus {
        guard request.version == 1 else { throw ChatServiceError("Unsupported chat protocol.") }
        let epoch = ContentPrivacy.shared.capture()
        guard ContentPrivacy.shared.permits(epoch) else { throw ChatServiceError("CLI chat is unavailable during private sessions.") }
        let coordinator = meetingChatCoordinator
        let status: ChatTurnStatus
        switch request.action {
        case .ask, .follow:
            guard let message = request.message, (request.action == .follow) == (request.threadID != nil),
                  request.meetingIDs?.allSatisfy({ $0 > 0 }) != false,
                  request.meetingIDs?.isEmpty != true else { throw ChatServiceError("Invalid chat scope or message.") }
            let backend = MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend)
            guard canUseSummaryProvider(backend) else { throw ChatServiceError("Connect the selected model in AI Settings.") }
            let window = backend == .openRouter ? appState.openRouterSummaryModels.first { $0.id == config.openRouterModel }?.contextWindowTokens : nil
            let turn = try await coordinator.startClientTurn(question: message, sessionID: request.threadID,
                meetingIDs: request.meetingIDs, config: config, contextWindowTokens: window, mcpServer: request.mcpServer)
            status = ChatTurnStatus(turn)
        case .status, .stop, .steer:
            let target = request.turnID ?? (request.action == .status ? coordinator.activeTurnID : nil)
            guard let id = target else { throw ChatServiceError("No active chat turn.") }
            if request.action != .status {
                guard let attempt = request.attemptID, coordinator.activeTurnID == id,
                      coordinator.activeRequestID == attempt else { throw ChatServiceError("The requested attempt is no longer active.") }
                if request.action == .stop { coordinator.stop() }
                else {
                    guard let value = request.message, coordinator.turnControl?.steer(value) == true else {
                        throw ChatServiceError("The turn could not accept this steering message.")
                    }
                }
            }
            status = try await coordinator.statusForClient(turnID: id)
        }
        guard ContentPrivacy.shared.permits(epoch) else { throw CancellationError() }
        return status
    }
}
