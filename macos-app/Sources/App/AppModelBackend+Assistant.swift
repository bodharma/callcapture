import Foundation

@available(macOS 14.2, *)
extension AppModelBackend {
    func assistantSnapshot() async throws -> AssistantSnapshot {
        let model = try requireModel()
        return await MainActor.run { model.assistant.snapshot }
    }

    func assistantCommand(_ command: AssistantCommand) async throws -> AssistantSnapshot {
        try command.validate()
        let model = try requireModel()
        let controller = await MainActor.run { model.assistant }
        if command.action == "discover", let configuration = command.configuration {
            try await MainActor.run { try Self.saveAssistantTokens(command, controller: controller) }
            await controller.checkProviders(configuration)
        } else {
            try await MainActor.run {
                if command.action == "start", let configuration = command.configuration {
                    try Self.saveAssistantTokens(command, controller: controller)
                    if configuration.sttProvider == "existing-live", configuration.mode == .copilot, !model.liveMeeting.isRunning {
                        throw AssistantError.invalid("Start recording with the existing local live transcript enabled, or choose VoiceStudio streaming recognition.")
                    }
                    controller.begin(configuration, recordingID: configuration.sttProvider == "existing-live" ? model.liveMeeting.model.document.sessionID : nil)
                } else {
                    switch command.action {
                    case "stop", "emergency-stop": controller.stop()
                    case "speak": try controller.speak(command.text ?? "", approved: command.approved == true)
                    case "mute": controller.setMuted(command.muted ?? true)
                    case "takeover": controller.takeOver()
                    case "pause": controller.pause()
                    case "resume": controller.resume()
                    case "prepare-vad": controller.prepareVAD()
                    default: throw AssistantError.invalid("Unknown assistant action.")
                    }
                }
            }
        }
        return await MainActor.run { controller.snapshot }
    }

    @MainActor private static func saveAssistantTokens(_ command: AssistantCommand, controller: AssistantController) throws {
        guard !controller.active else { throw AssistantError.invalid("Stop the assistant before changing its providers or credentials.") }
        if let token = command.speechToken { KeychainHelper.save(token, for: "assistant_speech_token") }
        if let token = command.llmToken { KeychainHelper.save(token, for: "assistant_llm_token") }
    }
}
