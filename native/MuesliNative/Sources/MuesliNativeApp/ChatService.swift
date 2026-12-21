import Foundation
import MuesliCore

extension MuesliController {
    @MainActor func startChatService() {
        guard chatSocketServer == nil else { return }
        chatSocketServer = startBundledCLIService(socketName: "chat-v1.sock") { [weak self] object in
            do {
                let request = try JSONDecoder().decode(ChatServiceRequest.self, from: JSONSerialization.data(withJSONObject: object))
                guard let self else { throw CancellationError() }
                let epoch = ContentPrivacy.shared.capture()
                let readStatus = try await self.handleChatRequest(request, epoch: epoch)
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(readStatus()))
                guard ContentPrivacy.shared.permits(epoch) else { throw CancellationError() }
                return ["status": object]
            } catch {
                return ["error": error.localizedDescription]
            }
        }
    }

    @MainActor func startBundledCLIService(socketName: String, handler: @escaping AutoTypeSocketServer.Handler) -> AutoTypeSocketServer? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let cli = executable.deletingLastPathComponent().appendingPathComponent("muesli-cli")
        guard let requirement = AutoTypeService.helperRequirement(cli) else { return nil }
        let directory = AppIdentity.supportDirectoryURL
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try AutoTypeSocketServer(path: directory.appendingPathComponent(socketName).path,
                                            peerRequirement: requirement, handler: handler)
        } catch {
            fputs("[local IPC] Could not start \(socketName).\n", stderr)
            return nil
        }
    }

    @MainActor private func handleChatRequest(_ request: ChatServiceRequest, epoch: ContentPrivacy.Session) async throws -> @Sendable () throws -> ChatTurnStatus {
        guard request.version == 1 else { throw ChatServiceError("Unsupported chat protocol.") }
        guard ContentPrivacy.shared.permits(epoch) else { throw ChatServiceError("CLI chat is unavailable during private sessions.") }
        let coordinator = meetingChatCoordinator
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
            let registered = ChatTurnStatus(turn)
            return { registered }
        case .stop:
            guard let turnID = request.turnID, let attemptID = request.attemptID else {
                throw ChatServiceError("Stopping a turn requires its turn and attempt IDs.")
            }
            return try await coordinator.stopForClient(turnID: turnID, attemptID: attemptID)
        case .status, .steer:
            let target = request.turnID ?? (request.action == .status ? coordinator.activeTurnID : nil)
            guard let id = target else { throw ChatServiceError("No active chat turn.") }
            if request.action == .steer {
                guard let attempt = request.attemptID, coordinator.activeTurnID == id,
                      coordinator.activeRequestID == attempt else { throw ChatServiceError("The requested attempt is no longer active.") }
                guard let value = request.message, coordinator.turnControl?.steer(value) == true else {
                    throw ChatServiceError("The turn could not accept this steering message.")
                }
            }
            return try await coordinator.prepareStatusForClient(turnID: id)
        }
    }
}
