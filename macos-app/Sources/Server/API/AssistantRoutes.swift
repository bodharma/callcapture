import Foundation
import Hummingbird

struct AssistantCommand: Codable {
    let action: String
    var configuration: AssistantConfiguration?
    var text: String?
    var approved: Bool?
    var muted: Bool?
    var speechToken: String?
    var llmToken: String?

    func validate() throws {
        guard ["discover", "start", "stop", "emergency-stop", "speak", "mute", "takeover", "pause", "resume", "prepare-vad"].contains(action),
              text.map({ $0.count <= 4000 }) ?? true,
              [speechToken, llmToken].compactMap({ $0 }).allSatisfy({ $0.utf8.count <= 8192 && $0.utf8.allSatisfy({ (33...126).contains($0) }) }) else {
            throw AssistantError.invalid("Unknown assistant action or oversized/invalid input.")
        }
        if ["start", "discover"].contains(action), configuration == nil { throw AssistantError.invalid("Include the assistant configuration.") }
        if let configuration {
            _ = try configuration.validatedForDiscovery()
            _ = try LocalProviderEndpoint(configuration.speechURL)
            _ = try LocalProviderEndpoint(configuration.llmURL)
        }
        if action == "start" { _ = try configuration?.validated() }
    }
}

func addAssistantRoutes(to router: Router<BasicRequestContext>, backend: any AppBackend) {
    router.get("api/assistant") { _, _ in
        await apiResult { APIResponse.json(try await backend.assistantSnapshot()) }
    }
    router.post("api/assistant") { request, _ in
        do {
            let command = try await RequestBody.decode(AssistantCommand.self, from: request, limit: 40 * 1024)
            try command.validate()
            return APIResponse.json(try await backend.assistantCommand(command), status: command.action == "start" ? .accepted : .ok)
        } catch let error as AssistantError {
            return APIResponse.badRequest(error.localizedDescription)
        } catch is DecodingError {
            return APIResponse.badRequest("Send a valid assistant action and complete configuration as JSON.")
        } catch { return APIResponse.from(error) }
    }
}

extension AppBackend {
    func assistantSnapshot() async throws -> AssistantSnapshot { throw BackendError.unavailable }
    func assistantCommand(_ command: AssistantCommand) async throws -> AssistantSnapshot { throw BackendError.unavailable }
}
