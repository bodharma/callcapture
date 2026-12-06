import AVFoundation
import Foundation

struct ProviderCapabilities: Codable, Sendable {
    var id: String
    var modelIDs: [String] = []
    var languages: [String] = []
    var sampleRates: [Double] = []
    var streaming = false
    var cancellation = true
    var ready = false
}

enum AssistantAudioSource: String, Codable, Sendable { case remote, microphone, synthetic, outgoing }

struct AssistantAudioFrame: Sendable {
    let samples: [Float]
    let sampleRate: Double
    let channels: Int
    let source: AssistantAudioSource
    let timestamp: Double
    var sampleOffset: Int64 = 0
    var duration: Double { Double(samples.count) / sampleRate / Double(channels) }

    func mono(at rate: Double) throws -> [Float] {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 192_000,
              rate.isFinite, rate >= 8_000, rate <= 192_000, (1...8).contains(channels),
              !samples.isEmpty, samples.count % channels == 0,
              samples.count <= Int(sampleRate) * channels * 2,
              samples.allSatisfy(\.isFinite) else { throw AssistantError.invalid("Invalid PCM format or samples.") }
        let mono = stride(from: 0, to: samples.count, by: channels).map { offset in
            samples[offset..<(offset + channels)].reduce(0, +) / Float(channels)
        }
        if sampleRate == rate { return mono }
        return try AssistantPCMConverter().convert(self, to: rate)
    }
}

enum AssistantError: LocalizedError {
    case invalid(String)
    case responseLimitReached
    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .responseLimitReached: return "Reply reached the token limit. Increase Maximum reply tokens or ask for a shorter reply."
        }
    }
}

struct AssistantModel: Codable, Sendable, Identifiable {
    var id: String
}

struct AssistantVoice: Codable, Sendable, Identifiable {
    var id: String
    var name: String
    var language: String?
}

struct VoiceStudioDiscovery: Sendable {
    var serviceVersion: String
    var protocolVersion: String
    var transcriptionPath: String
    var models: [AssistantModel]
    var voices: [AssistantVoice]
    var capabilities: ProviderCapabilities
}

enum SpeechRecognitionEvent: Sendable {
    case ready
    case partial(String)
    case final(String)
}

struct SpeechSynthesisRequest: Sendable {
    var text: String
    var model: String
    var voiceID: String
    var language: String? = nil
}

struct AssistantMessage: Codable, Sendable {
    var role: String
    var content: String
}

@MainActor protocol AudioCaptureProvider: AnyObject {
    var capabilities: ProviderCapabilities { get }
    var overflowed: Bool { get }
    func start(outputUID: String, microphoneUID: String?, processID: Int32?) async throws
    func take() -> AssistantAudioFrame?
    func stop() async
    func emergencyStop()
}

@MainActor protocol AudioOutputProvider: AnyObject {
    var capabilities: ProviderCapabilities { get }
    var queuedSeconds: Double { get }
    var speechQueuedSeconds: Double { get }
    var level: Float { get }
    var deviceIsAvailable: Bool { get }
    func start(deviceUID: String) async throws
    func enqueue(_ frame: AssistantAudioFrame, generation: UUID, gain: Float) throws
    func drain(generation: UUID) async throws
    func flush(generation: UUID)
    func stop()
}

extension AudioOutputProvider { var speechQueuedSeconds: Double { queuedSeconds } }

@MainActor protocol SpeechRecognitionProvider: AnyObject {
    var capabilities: ProviderCapabilities { get }
    func start(language: String) async throws -> AsyncThrowingStream<SpeechRecognitionEvent, Error>
    func send(_ frame: AssistantAudioFrame) async throws
    func finish() async throws
    func cancel()
}

@MainActor protocol TextToSpeechProvider: AnyObject {
    var capabilities: ProviderCapabilities { get }
    func synthesize(_ request: SpeechSynthesisRequest) -> AsyncThrowingStream<AssistantAudioFrame, Error>
    func cancel()
}

@MainActor protocol DiscoverableSpeechProvider: TextToSpeechProvider {
    func discover() async throws -> VoiceStudioDiscovery
}

@MainActor protocol LanguageModelProvider: AnyObject {
    var capabilities: ProviderCapabilities { get }
    func models() async throws -> [AssistantModel]
    func tokens(messages: [AssistantMessage], model: String, maxTokens: Int, contextWindow: Int) -> AsyncThrowingStream<String, Error>
    func cancel()
}

@MainActor protocol VoiceActivityDetector: AnyObject {
    var capabilities: ProviderCapabilities { get }
    func prepare() async throws
    func probability(samples: [Float]) async throws -> Float
    func reset()
}

protocol TurnDetectionProvider {
    var capabilities: ProviderCapabilities { get }
    mutating func update(speech: Bool, timestamp: Double) -> Bool
    mutating func reset()
}

@MainActor protocol ConversationOrchestrator: AnyObject {
    func events() -> AsyncStream<AssistantEvent>
    var capabilities: ProviderCapabilities { get }
    func start(_ configuration: AssistantConfiguration) async
    func stop()
    func takeOver()
}

protocol ConversationContextStore {
    var capabilities: ProviderCapabilities { get }
    var messages: [AssistantMessage] { get }
    mutating func append(role: String, text: String)
}

protocol SessionMetricsCollector {
    var capabilities: ProviderCapabilities { get }
    mutating func record(_ name: String, seconds: Double)
}

enum AssistantEvent: Sendable { case state(AssistantState), transcript(AssistantTranscriptLine) }

enum AssistantMode: String, Codable, CaseIterable { case recording, copilot, manual, assisted, sandbox }
enum AssistantState: String, Codable, Sendable { case idle, initializing, listening, thinking, speaking, interrupted, manualTakeover, paused, error, stopped }
enum MicrophoneRoute: String, Codable { case off, mix, exclusive }

struct AssistantConfiguration: Codable {
    var mode: AssistantMode = .copilot
    var speechURL = "http://127.0.0.1:3900"
    var llmURL = "http://127.0.0.1:11434/v1"
    var inputOutputUID = ""
    var microphoneUID = ""
    var outputUID = ""
    var processID: Int32?
    var inputSource: AssistantAudioSource = .remote
    var sttProvider = "voicestudio"
    var llmProvider = "local-openai"
    var ttsModel = ""
    var llmModel = ""
    var voiceID = ""
    var language = "en"
    var objective = ""
    var persona = "Helpful conversation assistant"
    var approvedFacts = ""
    var notes = ""
    var voiceAuthorized = false
    var participantsAware = false
    var microphoneRoute: MicrophoneRoute = .off
    var endpointMilliseconds = 700
    var contextWindow = 4096
    var maxTokens = 512
    var gain: Float = 0.8
    var retainTranscript = false
}
