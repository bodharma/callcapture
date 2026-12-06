import AVFoundation
import Foundation
import Testing
@testable import CallCapture

/// Explicit local QA only; never opens a microphone, playback device or external service.
@MainActor @Suite("Opt-in local speech integration") struct AssistantLiveIntegrationTests {
    nonisolated private static let enabled = ProcessInfo.processInfo.environment["CALLCAPTURE_LIVE_QA"] == "1"

    @Test(.enabled(if: Self.enabled))
    func liveDiscoveryUsesTheProductionAdapter() async throws {
        let provider = try VoiceStudioSpeechProvider(baseURL: "http://127.0.0.1:3900")
        let result = try await provider.discover()
        #expect(result.protocolVersion == "1.0")
        #expect(!result.models.isEmpty)
        #expect(result.transcriptionPath.hasPrefix("/"))
        print("Live speech discovery: version=\(result.serviceVersion), models=\(result.models.count), profiles=\(result.voices.count)")
    }

    @Test(.enabled(if: Self.enabled && ProcessInfo.processInfo.environment["CALLCAPTURE_QA_WAV"] != nil))
    func liveStreamingTranscriptionOfExplicitSyntheticFile() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CALLCAPTURE_QA_WAV"])
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        try #require(file.processingFormat.sampleRate == 16_000)
        try #require(file.processingFormat.channelCount == 1)
        guard file.length > 0, file.length <= 16_000 * 30,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw AssistantError.invalid("Live QA requires up to 30 seconds of mono 16 kHz synthetic audio.")
        }
        try file.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: try #require(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
        let recognizer = try VoiceStudioRecognizer(baseURL: "http://127.0.0.1:3900")
        defer { recognizer.cancel() }
        let began = ProcessInfo.processInfo.systemUptime
        let events = try await recognizer.start(language: ProcessInfo.processInfo.environment["CALLCAPTURE_QA_LANGUAGE"] ?? "en")
        let consumer = Task { @MainActor in
            var partials = 0
            var firstPartial: Double?
            var final = ""
            for try await event in events {
                switch event {
                case .ready: break
                case .partial:
                    partials += 1
                    if firstPartial == nil { firstPartial = ProcessInfo.processInfo.systemUptime - began }
                case .final(let text): final = text
                }
            }
            return (final, partials, firstPartial)
        }
        defer { consumer.cancel() }
        for offset in stride(from: 0, to: samples.count, by: 512) {
            let block = Array(samples[offset..<min(samples.count, offset + 512)])
            try await recognizer.send(.init(samples: block, sampleRate: 16_000, channels: 1, source: .remote,
                timestamp: began + Double(offset) / 16_000, sampleOffset: Int64(offset)))
            try await Task.sleep(for: .seconds(Double(block.count) / 16_000))
        }
        let ended = ProcessInfo.processInfo.systemUptime
        try await recognizer.finish()
        let (text, partials, firstPartial) = try await consumer.value
        let latency = ProcessInfo.processInfo.systemUptime - ended
        #expect(!text.isEmpty)
        for expected in (ProcessInfo.processInfo.environment["CALLCAPTURE_QA_WORDS"] ?? "local,meeting").split(separator: ",") {
            #expect(text.localizedCaseInsensitiveContains(String(expected)))
        }
        print("Live streaming STT: audio_seconds=\(Double(samples.count) / 16_000), partials=\(partials), first_partial_seconds=\(firstPartial.map { String($0) } ?? "unavailable"), final_after_input_seconds=\(latency), synthetic_text=\(String(text.prefix(256)))")
    }

    @Test(.enabled(if: Self.enabled && ProcessInfo.processInfo.environment["CALLCAPTURE_QA_LLM_URL"] != nil))
    func liveLanguageModelStreamsCancelsAndRecovers() async throws {
        let environment = ProcessInfo.processInfo.environment
        let provider = try LocalLanguageModelProvider(baseURL: try #require(environment["CALLCAPTURE_QA_LLM_URL"]))
        defer { provider.cancel() }
        let selected = try #require(environment["CALLCAPTURE_QA_LLM_MODEL"])
        #expect(try await provider.models().contains { $0.id == selected })
        let system = AssistantMessage(role: "system", content: "Suggest one short spoken reply for an authorized test conversation. Use only the supplied facts. Include the confirmed time exactly as 09:00 and do not mention any other time. Reply in the participant's language. Do not include analysis, tags or tool calls.")
        let clock = try NSRegularExpression(pattern: #"\b(?:[01]?\d|2[0-3]):[0-5]\d\b"#)
        for (language, prompt) in [
            ("en", "Approved fact: I can attend tomorrow at 09:00. Participant: Can you make the meeting tomorrow morning?"),
            ("uk", "Підтверджений факт: можу прийти завтра о 09:00. Учасник: Тобі підходить зустріч завтра вранці?")
        ] {
            let began = ProcessInfo.processInfo.systemUptime
            var firstToken: Double?
            var events = 0
            var reply = ""
            for try await token in provider.tokens(messages: [system, .init(role: "user", content: prompt)], model: selected, maxTokens: 96, contextWindow: 4096) {
                if firstToken == nil { firstToken = ProcessInfo.processInfo.systemUptime - began }
                events += 1
                reply += token
            }
            #expect(!reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(reply.utf8.count <= 1024)
            #expect(!reply.contains("<think>"))
            let times = clock.matches(in: reply, range: NSRange(reply.startIndex..., in: reply)).compactMap {
                Range($0.range, in: reply).map { String(reply[$0]) }
            }
            #expect(times == ["09:00"])
            if language == "uk" { #expect(reply.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }) }
            print("Live LLM: language=\(language), first_token_seconds=\(firstToken.map { String($0) } ?? "unavailable"), completion_seconds=\(ProcessInfo.processInfo.systemUptime - began), token_events=\(events), synthetic_reply=\(reply)")
        }
        var iterator = provider.tokens(messages: [.init(role: "user", content: "Count from one to one hundred, writing each number on its own line.")], model: selected, maxTokens: 512, contextWindow: 4096).makeAsyncIterator()
        try #require(try await iterator.next() != nil)
        let cancelled = ProcessInfo.processInfo.systemUptime
        provider.cancel()
        var queued = 0
        do {
            while try await iterator.next() != nil {
                queued += 1
                if queued > 128 { Issue.record("Cancelled provider exceeded its bounded token queue"); break }
            }
            Issue.record("Expected cancellation to end the live token stream")
        } catch {
            #expect(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        print("Live LLM cancellation: seconds=\(ProcessInfo.processInfo.systemUptime - cancelled), queued_events=\(queued)")
        var recovered = ""
        for try await token in provider.tokens(messages: [.init(role: "user", content: "Give a short greeting in English.")], model: selected, maxTokens: 32, contextWindow: 4096) { recovered += token }
        #expect(!recovered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test(.enabled(if: Self.enabled && ProcessInfo.processInfo.environment["CALLCAPTURE_QA_VOICE_ID"] != nil))
    func liveAuthorizedVoiceStreamsToExplicitLocalWAV() async throws {
        let environment = ProcessInfo.processInfo.environment
        let voiceID = try #require(environment["CALLCAPTURE_QA_VOICE_ID"])
        let model = environment["CALLCAPTURE_QA_TTS_MODEL"] ?? "omnivoice"
        let text = environment["CALLCAPTURE_QA_TTS_TEXT"] ?? "Це синтетичний голос для локального тесту."
        try #require(text.unicodeScalars.count <= 300)
        let url = URL(fileURLWithPath: try #require(environment["CALLCAPTURE_QA_TTS_WAV"]))
        try #require(url.pathExtension.lowercased() == "wav")
        try #require(!FileManager.default.fileExists(atPath: url.path))
        let provider = try VoiceStudioSpeechProvider(baseURL: "http://127.0.0.1:3900")
        defer { provider.cancel() }
        let discovery = try await provider.discover()
        try #require(discovery.voices.contains { $0.id == voiceID })
        try #require(discovery.models.contains { $0.id == model })
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ]
        let staging = url.deletingLastPathComponent().appendingPathComponent("callcapture-qa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let temporary = staging.appendingPathComponent("stream.wav")
        var file: AVAudioFile?
        defer {
            file = nil
            try? FileManager.default.removeItem(at: staging)
        }
        file = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let began = ProcessInfo.processInfo.systemUptime
        var firstAudio: Double?
        var frames = 0
        var samples = 0
        var energy = 0.0
        var peak: Float = 0
        for try await frame in provider.synthesize(.init(text: text, model: model, voiceID: voiceID, language: environment["CALLCAPTURE_QA_LANGUAGE"])) {
            if firstAudio == nil { firstAudio = ProcessInfo.processInfo.systemUptime - began }
            try #require(frame.sampleRate == 24_000 && frame.channels == 1 && frame.source == .synthetic)
            try #require(!frame.samples.isEmpty && frame.samples.count <= 960 && frame.samples.allSatisfy(\.isFinite))
            let writer = try #require(file)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: AVAudioFrameCount(frame.samples.count)))
            let output = try #require(buffer.floatChannelData?[0])
            buffer.frameLength = AVAudioFrameCount(frame.samples.count)
            frame.samples.withUnsafeBufferPointer { output.update(from: $0.baseAddress!, count: $0.count) }
            try writer.write(from: buffer)
            frames += 1
            samples += frame.samples.count
            for value in frame.samples { energy += Double(value) * Double(value); peak = max(peak, abs(value)) }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - began
        file = nil
        try #require(samples > 0 && frames > 1)
        #expect(sqrt(energy / Double(samples)) > 0.00001)
        #expect(peak <= 1)
        let saved = try AVAudioFile(forReading: temporary)
        #expect(saved.length == AVAudioFramePosition(samples))
        #expect(saved.fileFormat.sampleRate == 24_000 && saved.fileFormat.channelCount == 1)
        #expect(saved.fileFormat.commonFormat == .pcmFormatInt16)
        let header = try FileHandle(forReadingFrom: temporary)
        defer { try? header.close() }
        let bytes = try #require(try header.read(upToCount: 12))
        #expect(bytes.prefix(4) == Data("RIFF".utf8) && bytes.suffix(4) == Data("WAVE".utf8))
        // A hard link publishes the owned WAV atomically and refuses an existing destination.
        try FileManager.default.linkItem(at: temporary, to: url)
        print("Live TTS: first_audio_seconds=\(firstAudio.map { String($0) } ?? "unavailable"), total_seconds=\(elapsed), audio_seconds=\(Double(samples) / 24_000), frames=\(frames), rms=\(sqrt(energy / Double(samples))), peak=\(peak), delivered_stream_rtf=\(elapsed / (Double(samples) / 24_000))")
    }

    @Test(.enabled(if: Self.enabled && ProcessInfo.processInfo.environment["CALLCAPTURE_QA_PARTICIPANT_TRANSCRIPT"] != nil))
    func liveCopilotUsesCommittedTranscriptWithoutOpeningAudioDevices() async throws {
        guard #available(macOS 14.2, *) else { return }
        let environment = ProcessInfo.processInfo.environment
        let text = try #require(environment["CALLCAPTURE_QA_PARTICIPANT_TRANSCRIPT"])
        try #require(!text.isEmpty && text.utf8.count <= 4096)
        let capture = AssistantTestCapture()
        let output = AssistantTestOutput()
        let controller = AssistantController(capture: capture, output: output)
        defer { controller.stop() }
        var configuration = AssistantConfiguration()
        configuration.mode = .copilot
        configuration.sttProvider = "existing-live"
        configuration.llmURL = try #require(environment["CALLCAPTURE_QA_LLM_URL"])
        configuration.llmModel = try #require(environment["CALLCAPTURE_QA_LLM_MODEL"])
        configuration.language = "uk"
        configuration.contextWindow = 4096
        configuration.maxTokens = 96
        configuration.objective = "Дай одну коротку природну відповідь українською на запитання учасника. Обов’язково назви підтверджений час зустрічі словами."
        func waitForReplyState() async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while controller.state != .listening, controller.error == nil, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(controller.error == nil)
            try #require(controller.state == .listening)
        }
        for (time, spoken) in [("09:00", #"\bдев[’'ʼ]?ятій\b"#), ("07:00", #"\b(?:сьомій|сім)\b"#)] {
            configuration.approvedFacts = "Я можу прийти на зустріч завтра о \(time)."
            controller.begin(configuration, recordingID: "synthetic-local-qa")
            try await waitForReplyState()
            let began = ProcessInfo.processInfo.systemUptime
            controller.ingestRecorded(.init(id: "synthetic-turn", source: .system, start: 0, end: 3, text: text, language: "uk"), sessionID: "synthetic-local-qa")
            try await waitForReplyState()
            #expect(controller.suggestion.range(of: spoken, options: [.regularExpression, .caseInsensitive]) != nil)
            #expect(controller.suggestion.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression) == nil)
            #expect(!controller.suggestion.localizedCaseInsensitiveContains("вечора"))
            #expect(!controller.suggestion.contains("<think>"))
            #expect(controller.transcript.count == 1 && controller.transcript.first?.text == text)
            #expect(capture.starts == 0 && output.frames == 0 && !output.capabilities.ready)
            print("Pipeline approved time: \(time)")
            print("Pipeline Copilot: seconds=\(ProcessInfo.processInfo.systemUptime - began), synthetic_reply=\(controller.suggestion)")
        }
    }
}
