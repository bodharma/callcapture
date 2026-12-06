import AVFoundation
import Darwin
import FluidAudio
import Foundation
import Observation

@available(macOS 14.2, *)
@MainActor @Observable final class AssistantController: ConversationOrchestrator {
    private(set) var configuration = AssistantConfiguration()
    private(set) var state: AssistantState = .idle { didSet { if state != oldValue { publish(.state(state)) } } }
    private(set) var error: String?
    private(set) var suggestion = ""
    private(set) var partial = ""
    private(set) var muted = false
    private(set) var transcript: [AssistantTranscriptLine] = []
    private(set) var discovery: VoiceStudioDiscovery?
    private(set) var llmModels: [AssistantModel] = []
    private var metrics = AssistantMetrics()
    private var resources = AssistantResourceSampler()
    private var context = RollingConversationContext(system: "")
    private var speech: (any DiscoverableSpeechProvider)?
    private var llm: (any LanguageModelProvider)?
    private final class RecognitionTurn {
        let provider: any SpeechRecognitionProvider
        let source: AssistantAudioSource
        var reader: Task<Void, Never>?
        var finisher: Task<Void, Never>?
        var ended: Double?
        var summary: String?
        var suppressReply = false
        init(provider: any SpeechRecognitionProvider, source: AssistantAudioSource) {
            self.provider = provider; self.source = source
        }
    }
    private var turns: [RecognitionTurn] = []
    private var currentTurn: RecognitionTurn? { turns.last.flatMap { $0.ended == nil && $0.summary == nil ? $0 : nil } }
    private var listeningRevision = UUID()
    private var probeRevision = UUID()
    private var recordingID: String?
    @ObservationIgnored private var subscribers: [UUID: AsyncStream<AssistantEvent>.Continuation] = [:]
    var capabilities: ProviderCapabilities { .init(id: "local-conversation", streaming: true, ready: audioTask != nil) }
    func events() -> AsyncStream<AssistantEvent> {
        let (stream, continuation) = AsyncStream<AssistantEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        guard subscribers.count < 8 else { continuation.finish(); return stream }
        let id = UUID()
        subscribers[id] = continuation
        continuation.yield(.state(state))
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.subscribers.removeValue(forKey: id) } }
        return stream
    }
    private func publish(_ event: AssistantEvent) { for subscriber in subscribers.values { subscriber.yield(event) } }

    private let capture: any AudioCaptureProvider
    private let output: any AudioOutputProvider
    private let vad: any VoiceActivityDetector
    private let makeSpeech: @MainActor (String, String) throws -> any DiscoverableSpeechProvider
    private let makeLLM: @MainActor (String, String) throws -> any LanguageModelProvider
    private let makeRecognizer: @MainActor (String, String, String) throws -> any SpeechRecognitionProvider
    private var converter = AssistantPCMConverter()
    private var endpoint = EndpointTurnDetector(silenceSeconds: 0.7)
    private var audioTask: Task<Void, Never>?
    private var replyTask: Task<Void, Never>?
    private var setupTask: Task<Void, Never>?
    private var monitor: DispatchSourceMemoryPressure?
    private var generation = UUID()
    private var session = UUID()
    private var vadSamples: [Float] = []
    private var preRoll: [Float] = []
    private var inputLevel: Float = 0
    private var lastFrameEnd: Double?
    private var lastSampleOffset: Int64? = 0
    private var lastSpeech = 0.0
    private var endOfTurn = 0.0
    private var microphoneEnabled = false
    private var seenRecordedTurns = Set<String>()
    private var cpuLastTime = ProcessInfo.processInfo.systemUptime
    private var cpuLastUsage = 0.0
    private var cpuPercent = 0.0
    private var peakMemory = 0.0

    init(capture: (any AudioCaptureProvider)? = nil, output: (any AudioOutputProvider)? = nil,
         vad: (any VoiceActivityDetector)? = nil,
         makeSpeech: @escaping @MainActor (String, String) throws -> any DiscoverableSpeechProvider = { try VoiceStudioSpeechProvider(baseURL: $0, bearer: $1) },
         makeLLM: @escaping @MainActor (String, String) throws -> any LanguageModelProvider = { try LocalLanguageModelProvider(baseURL: $0, bearer: $1) },
         makeRecognizer: @escaping @MainActor (String, String, String) throws -> any SpeechRecognitionProvider = { try VoiceStudioRecognizer(baseURL: $0, bearer: $1, transcriptionPath: $2) }) {
        self.capture = capture ?? NativeConversationCapture(); self.output = output ?? NativeConversationOutput()
        self.vad = vad ?? SileroActivityDetector(); self.makeSpeech = makeSpeech; self.makeLLM = makeLLM; self.makeRecognizer = makeRecognizer
    }

    var active: Bool { ![.idle, .error, .stopped].contains(state) }

    func begin(_ configuration: AssistantConfiguration, recordingID: String? = nil) {
        stop()
        transcript = []; suggestion = ""; context = .init(system: "")
        self.configuration = configuration
        self.recordingID = recordingID
        state = .initializing
        let revision = session
        setupTask = Task { await configure(configuration, revision: revision) }
    }

    func checkProviders(_ proposed: AssistantConfiguration) async {
        guard !active else { return }
        let revision = UUID()
        probeRevision = revision
        let current = { self.probeRevision == revision && !self.active && !Task.isCancelled }
        do { _ = try proposed.validatedForDiscovery() } catch { self.error = error.localizedDescription; return }
        var problems: [String] = []
        var selectedSpeech: (any DiscoverableSpeechProvider)?
        var selectedDiscovery: VoiceStudioDiscovery?
        var selectedLLM: (any LanguageModelProvider)?
        var models: [AssistantModel] = []
        do {
            let provider = try makeSpeech(proposed.speechURL, KeychainHelper.load(for: "assistant_speech_token"))
            selectedDiscovery = try await provider.discover()
            selectedSpeech = provider
        } catch { problems.append(error.localizedDescription) }
        guard current() else { return }
        do {
            let provider = try makeLLM(proposed.llmURL, KeychainHelper.load(for: "assistant_llm_token"))
            models = try await provider.models()
            selectedLLM = provider
        } catch { problems.append(error.localizedDescription) }
        guard current() else { return }
        configuration = proposed; speech = selectedSpeech; discovery = selectedDiscovery; llm = selectedLLM; llmModels = models
        error = problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    func prepareVAD() {
        guard !active else { return }
        stop()
        state = .initializing; error = nil
        let revision = session
        setupTask = Task {
            do {
                try checkSetup(revision)
                guard let silero = vad as? SileroActivityDetector else { throw AssistantError.invalid("The selected VAD has no model installer.") }
                try await silero.install()
                try checkSetup(revision)
                state = .idle
            } catch { if session == revision, !Task.isCancelled { fail(error.localizedDescription) } }
        }
    }

    func start(_ proposed: AssistantConfiguration) async {
        stop()
        state = .initializing
        await configure(proposed, revision: session)
    }

    private func checkSetup(_ revision: UUID) throws {
        try Task.checkCancellation()
        guard session == revision else { throw CancellationError() }
    }

    private func configure(_ proposed: AssistantConfiguration, revision: UUID) async {
        do {
            try checkSetup(revision)
            let next = try proposed.validated()
            if next.sttProvider == "existing-live", recordingID?.isEmpty != false {
                throw AssistantError.invalid("Start an active local live recording before attaching Copilot.")
            }
            configuration = next; state = .initializing; error = nil; muted = false
            suggestion = ""; partial = ""; transcript = []; metrics = .init(); resources = .init()
            lastFrameEnd = nil; lastSampleOffset = 0; vadSamples = []; preRoll = []; endOfTurn = 0
            seenRecordedTurns = []; context = .init(system: next.systemPrompt, maxCharacters: max(512, next.contextWindow - next.maxTokens - 256))
            if next.mode == .recording { state = .idle; return }
            installMemoryMonitor()
            if next.mode != .manual {
                let provider = try makeLLM(next.llmURL, KeychainHelper.load(for: "assistant_llm_token"))
                let models = try await provider.models()
                try checkSetup(revision)
                guard models.contains(where: { $0.id == next.llmModel }) else { throw AssistantError.invalid("Select an installed instruction model from the local LLM model list.") }
                llmModels = models; llm = provider
            }
            if next.sttProvider != "existing-live" {
                let provider = try makeSpeech(next.speechURL, KeychainHelper.load(for: "assistant_speech_token"))
                let result = try await provider.discover()
                try checkSetup(revision)
                discovery = result; speech = provider
            }
            if [.manual, .assisted, .sandbox].contains(next.mode) {
                guard discovery?.voices.contains(where: { $0.id == next.voiceID }) == true,
                      discovery?.models.contains(where: { $0.id == next.ttsModel }) == true else { throw AssistantError.invalid("Selected speech model or voice profile is no longer installed. Refresh providers.") }
                try await output.start(deviceUID: next.outputUID)
                try checkSetup(revision)
                output.flush(generation: generation)
            }
            microphoneEnabled = next.inputSource == .microphone || next.microphoneRoute != .off
            let needsCapture = next.sttProvider != "existing-live" && (next.mode != .manual || microphoneEnabled)
            if needsCapture, next.mode != .manual {
                try await vad.prepare()
                try checkSetup(revision)
            }
            if needsCapture {
                let uid = next.inputOutputUID.isEmpty ? AudioDeviceEnumerator.defaultOutputDevice()?.uid : next.inputOutputUID
                guard let uid, uid != next.outputUID else { throw AssistantError.invalid("Select separate devices for incoming call audio and synthetic output.") }
                try await capture.start(outputUID: uid, microphoneUID: microphoneEnabled ? next.microphoneUID : nil, processID: next.processID)
                try checkSetup(revision)
            }
            endpoint = .init(silenceSeconds: Double(next.endpointMilliseconds) / 1000)
            converter = .init()
            startAudioLoop(session: revision)
            state = .listening
        } catch {
            if session == revision { fail(error.localizedDescription) }
        }
    }

    private func check(_ token: UUID) throws {
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
    }

    private func startAudioLoop(session current: UUID) {
        audioTask = Task {
            var deviceCheck = ProcessInfo.processInfo.systemUptime
            do {
                while !Task.isCancelled, session == current, active {
                    if let frame = capture.take() {
                        if frame.source == .microphone, output.capabilities.ready, configuration.microphoneRoute == .mix || (configuration.microphoneRoute == .exclusive && state == .manualTakeover) {
                            try output.enqueue(frame, generation: generation, gain: 1)
                        }
                        if frame.source == configuration.inputSource, ![.paused, .manualTakeover].contains(state), configuration.mode != .manual {
                            let revision = listeningRevision
                            do { try await consume(frame, revision: revision) }
                            catch { if self.session == current, listeningRevision == revision { throw error } }

                        }
                    } else {
                        if currentTurn != nil, ProcessInfo.processInfo.systemUptime - lastSpeech >= Double(configuration.endpointMilliseconds) / 1000 {
                            finishUtterance()
                        }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    if capture.overflowed { throw AssistantError.invalid("Incoming audio queue overflowed. Recording is intact; reduce model load and restart the assistant.") }
                    if ProcessInfo.processInfo.systemUptime - deviceCheck > 0.5 {
                        deviceCheck = ProcessInfo.processInfo.systemUptime
                        _ = resources.sample()
                        if [.manual, .assisted, .sandbox].contains(configuration.mode), !output.deviceIsAvailable {
                            throw AssistantError.invalid("The selected speech output disconnected. Reconnect it and restart the assistant.")
                        }
                    }
                }
            } catch is CancellationError { }
            catch { if self.session == current { fail(error.localizedDescription) } }
        }
    }

    private func consume(_ frame: AssistantAudioFrame, revision: UUID) async throws {
        let current = session
        let now = ProcessInfo.processInfo.systemUptime
        metrics.record("capture_delivery", seconds: max(0, now - frame.timestamp))
        if let lastSampleOffset, frame.sampleOffset > lastSampleOffset {
            metrics.record("dropped_audio_frames", seconds: Double(frame.sampleOffset - lastSampleOffset))
            throw AssistantError.invalid("Assistant audio frames were dropped. Recording continues; reduce model load and restart the assistant.")
        }
        lastSampleOffset = frame.sampleOffset + Int64(frame.samples.count / frame.channels)
        if let lastFrameEnd, frame.timestamp - lastFrameEnd > 0.08 {
            metrics.record("dropped_audio_seconds", seconds: frame.timestamp - lastFrameEnd)
            throw AssistantError.invalid("A gap was detected in assistant audio. Recording continues; restart the assistant after reducing load.")
        }
        lastFrameEnd = frame.timestamp + frame.duration
        inputLevel = frame.samples.map(abs).max() ?? 0
        vadSamples.append(contentsOf: try converter.convert(frame, to: 16_000))
        while vadSamples.count >= VadManager.chunkSize {
            let samples = Array(vadSamples.prefix(VadManager.chunkSize)); vadSamples.removeFirst(VadManager.chunkSize)
            let vadStart = ProcessInfo.processInfo.systemUptime
            let probability = try await vad.probability(samples: samples)
            guard session == current, listeningRevision == revision, !Task.isCancelled else { return }
            metrics.record("vad_inference", seconds: ProcessInfo.processInfo.systemUptime - vadStart)
            let speaking = probability >= 0.6
            let stamp = frame.timestamp + frame.duration - Double(vadSamples.count) / 16_000
            if speaking {
                lastSpeech = stamp
                if replyTask != nil { interrupt() }
                if currentTurn == nil { try await beginUtterance(samples: preRoll, timestamp: stamp - 0.512, revision: revision) }
                guard session == current, listeningRevision == revision else { return }
            }
            if let turn = currentTurn {
                try await turn.provider.send(.init(samples: samples, sampleRate: 16_000, channels: 1, source: frame.source, timestamp: max(0, stamp - 0.256)))
                guard session == current, listeningRevision == revision else { return }
                if endpoint.update(speech: speaking, timestamp: stamp) {
                    metrics.record("end_of_turn_delay", seconds: max(0, stamp - lastSpeech))
                    endOfTurn = ProcessInfo.processInfo.systemUptime
                    finishUtterance()
                }
            }
            preRoll = samples
        }
    }

    private func finishUtterance() {
        guard let turn = currentTurn else { return }
        endOfTurn = ProcessInfo.processInfo.systemUptime
        turn.ended = endOfTurn
        turn.finisher = Task {
            do { try await turn.provider.finish() }
            catch { if turns.contains(where: { $0 === turn }), !Task.isCancelled { fail(error.localizedDescription) } }
            turn.finisher = nil
        }
    }

    private func beginUtterance(samples: [Float], timestamp: Double, revision: UUID) async throws {
        guard turns.count < 4 else { throw AssistantError.invalid("Too many participant turns are awaiting final transcription.") }
        endpoint.reset()
        let provider = try makeRecognizer(configuration.speechURL,
            KeychainHelper.load(for: "assistant_speech_token"), discovery?.transcriptionPath ?? "/v1/audio/transcriptions/stream")
        let turn = RecognitionTurn(provider: provider, source: configuration.inputSource)
        turns.append(turn)
        partial = ""
        let began = ProcessInfo.processInfo.systemUptime
        let events = try await provider.start(language: configuration.language)
        guard listeningRevision == revision, currentTurn === turn, !Task.isCancelled else { provider.cancel(); return }
        turn.reader = Task {
            var partialSeen = false
            do {
                for try await event in events {
                    guard turns.contains(where: { $0 === turn }), !Task.isCancelled else { break }
                    switch event {
                    case .ready: break
                    case .partial(let text):
                        if currentTurn === turn { partial = text }
                        if !partialSeen { metrics.record("stt_first_partial", seconds: ProcessInfo.processInfo.systemUptime - began); partialSeen = true }
                    case .final(let text):
                        if currentTurn === turn || turns.last === turn { partial = "" }
                        if let ended = turn.ended { metrics.record("stt_final_after_endpoint", seconds: ProcessInfo.processInfo.systemUptime - ended) }
                        turn.summary = text
                        commitFinals()
                        return
                    }
                }
                if turns.contains(where: { $0 === turn }), !Task.isCancelled {
                    throw AssistantError.invalid("Transcription ended before the committed summary.")
                }
            } catch {
                if turns.contains(where: { $0 === turn }), !Task.isCancelled { fail(error.localizedDescription) }
            }
        }
        if !samples.isEmpty {
            try await provider.send(.init(samples: samples, sampleRate: 16_000, channels: 1, source: configuration.inputSource, timestamp: max(0, timestamp)))
        }
    }

    private func commitFinals() {
        while let turn = turns.first, let text = turn.summary {
            turns.removeFirst()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            appendTranscript(text, source: turn.source)
            context.append(role: "user", text: text)
            if turns.isEmpty, !turn.suppressReply, ![.manualTakeover, .paused].contains(state) { generateReply() }
        }
    }

    func recordingChanged(_ activeID: String?) {
        if let recordingID, recordingID != activeID { stop(); transcript = []; suggestion = ""; context = .init(system: "") }
    }

    func ingestRecorded(_ turn: LiveTurn, sessionID: String) {
        guard audioTask != nil, recordingID == sessionID, configuration.mode == .copilot, configuration.sttProvider == "existing-live",
              ![.paused, .manualTakeover].contains(state),
              (turn.source == .system ? AssistantAudioSource.remote : .microphone) == configuration.inputSource,
              seenRecordedTurns.insert(turn.id).inserted else { return }
        if seenRecordedTurns.count > 512 { seenRecordedTurns = [turn.id] }
        guard !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        appendTranscript(turn.text, source: configuration.inputSource)
        context.append(role: "user", text: turn.text)
        generateReply()
    }

    private func generateReply() {
        guard let llm else { return }
        interrupt()
        state = .thinking; error = nil; suggestion = ""
        let token = generation
        let messages = context.messages
        let started = ProcessInfo.processInfo.systemUptime
        replyTask = Task {
            var spokenResponse = ""
            do {
                try check(token)
                var pendingSentence = ""
                var firstToken = true
                for try await text in llm.tokens(messages: messages, model: configuration.llmModel, maxTokens: configuration.maxTokens, contextWindow: configuration.contextWindow) {
                    try check(token)
                    if firstToken { metrics.record("llm_first_token", seconds: ProcessInfo.processInfo.systemUptime - started); firstToken = false }
                    guard suggestion.count + text.count <= 8000 else { throw AssistantError.invalid("LLM response exceeded the spoken-response limit.") }
                    suggestion += text; pendingSentence += text
                    if configuration.mode == .sandbox, !muted {
                        while let boundary = pendingSentence.firstIndex(where: { ".!?。！？\n".contains($0) }) {
                            let end = pendingSentence.index(after: boundary)
                            let sentence = String(pendingSentence[..<end]); pendingSentence.removeSubrange(..<end)
                            if !sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                try await play(sentence, token: token)
                                spokenResponse += sentence
                            }
                        }
                    }
                }
                try check(token)
                if configuration.mode == .sandbox, !muted, !pendingSentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try await play(pendingSentence, token: token)
                }
                if configuration.mode == .sandbox, !muted { context.append(role: "assistant", text: suggestion) }
                state = .listening; replyTask = nil
            } catch is CancellationError { }
            catch AssistantError.responseLimitReached {
                if generation == token {
                    if !spokenResponse.isEmpty { context.append(role: "assistant", text: spokenResponse) }
                    error = AssistantError.responseLimitReached.localizedDescription
                    state = .listening; replyTask = nil
                }
            }
            catch { if generation == token { fail(error.localizedDescription) } }
        }
    }

    func speak(_ text: String, approved: Bool) throws {
        guard audioTask != nil, [.manual, .assisted].contains(configuration.mode), configuration.voiceAuthorized,
              configuration.mode != .assisted || approved, !muted, ![.error, .paused, .manualTakeover, .initializing].contains(state),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 4000 else {
            throw AssistantError.invalid("Speech is disabled. Start Manual speech, or explicitly approve a response in Assisted mode.")
        }
        interrupt(); let token = generation
        replyTask = Task {
            do {
                try await play(text, token: token); try check(token)
                context.append(role: "assistant", text: text); state = .listening; replyTask = nil
            } catch is CancellationError { }
            catch { if generation == token { fail(error.localizedDescription) } }
        }
    }

    private func play(_ text: String, token: UUID) async throws {
        try check(token)
        guard !muted, configuration.mode != .copilot, configuration.mode != .recording, let speech else { throw CancellationError() }
        if audioTask != nil { state = .speaking }
        let began = ProcessInfo.processInfo.systemUptime
        var first = true; var audioSeconds = 0.0
        for try await frame in speech.synthesize(.init(text: text, model: configuration.ttsModel, voiceID: configuration.voiceID,
            language: configuration.language == "auto" ? nil : configuration.language)) {
            try check(token)
            guard !muted else { throw CancellationError() }
            if first {
                metrics.record("tts_first_audio", seconds: ProcessInfo.processInfo.systemUptime - began)
                if endOfTurn > 0 { metrics.record("endpoint_to_output_scheduled", seconds: ProcessInfo.processInfo.systemUptime - endOfTurn) }
                first = false
            }
            var lastPending = output.speechQueuedSeconds
            let limit = ProcessInfo.processInfo.systemUptime + 5
            var progressDeadline = ProcessInfo.processInfo.systemUptime + 3
            while output.speechQueuedSeconds + frame.duration > 1.5 {
                try check(token)
                let pending = output.speechQueuedSeconds
                let now = ProcessInfo.processInfo.systemUptime
                if pending < lastPending { progressDeadline = now + 3 }
                guard output.deviceIsAvailable, now < min(progressDeadline, limit) else { throw AssistantError.invalid("Speech playback stopped making progress. Check the selected output device.") }
                lastPending = pending
                try await Task.sleep(for: .milliseconds(10))
            }
            try check(token)
            try output.enqueue(frame, generation: token, gain: configuration.gain)
            audioSeconds += frame.duration
        }
        try check(token)
        guard !first else { throw AssistantError.invalid("Speech provider returned no audio. Check the installed model and voice.") }
        metrics.record("tts_real_time_factor", seconds: (ProcessInfo.processInfo.systemUptime - began) / audioSeconds)
        try await output.drain(generation: token); try check(token)
        appendTranscript(text, source: .synthetic)
    }

    private func appendTranscript(_ text: String, source: AssistantAudioSource) {
        let line = AssistantTranscriptLine(id: UUID(), source: source, text: String(text.prefix(8000)), timestamp: ProcessInfo.processInfo.systemUptime)
        transcript.append(line); publish(.transcript(line))
        transcript = Array(transcript.suffix(200))
    }

    func interrupt() {
        let began = ProcessInfo.processInfo.systemUptime
        generation = UUID()
        replyTask?.cancel(); replyTask = nil
        llm?.cancel(); speech?.cancel(); output.flush(generation: generation)
        if state == .speaking || state == .thinking { state = .interrupted; metrics.record("interruption_to_flush", seconds: ProcessInfo.processInfo.systemUptime - began) }
    }
    func setMuted(_ value: Bool) {
        guard audioTask != nil, ![.paused, .manualTakeover].contains(state) else { return }
        if value { interrupt() }
        muted = value
        if state == .interrupted { state = .listening }
    }
    private func cancelRecognition(_ turn: RecognitionTurn) {
        turn.reader?.cancel(); turn.finisher?.cancel(); turn.provider.cancel()
        turn.reader = nil; turn.finisher = nil
    }
    private func suspendRecognition() {
        listeningRevision = UUID()
        if let turn = currentTurn { turns.removeLast(); cancelRecognition(turn) }
        for turn in turns { turn.suppressReply = true }
        partial = ""
    }
    func takeOver() { guard audioTask != nil else { return }; interrupt(); muted = true; suspendRecognition(); state = .manualTakeover }
    func pause() { guard audioTask != nil else { return }; interrupt(); suspendRecognition(); state = .paused }
    func resume() {
        guard audioTask != nil, [.paused, .manualTakeover].contains(state) else { return }
        muted = false; state = .listening; endpoint.reset(); vad.reset()
        lastFrameEnd = nil; lastSampleOffset = nil; vadSamples = []; preRoll = []
    }

    func stop() {
        let wasActive = active
        let retainedSession = session
        interrupt(); session = UUID(); probeRevision = UUID(); listeningRevision = UUID(); recordingID = nil
        setupTask?.cancel(); setupTask = nil; audioTask?.cancel(); audioTask = nil
        let abandoned = turns; turns.removeAll(); abandoned.forEach(cancelRecognition)
        vad.reset()
        output.stop(); capture.emergencyStop(); monitor?.cancel(); monitor = nil
        if wasActive, configuration.retainTranscript, !transcript.isEmpty {
            do {
                let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CallCapture/AssistantSessions")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(transcript).write(to: directory.appendingPathComponent("\(retainedSession.uuidString).json"), options: .atomic)
            } catch { self.error = "Assistant transcript could not be retained: \(error.localizedDescription)" }
        }
        state = .stopped; partial = ""; inputLevel = 0
    }

    private func fail(_ message: String) { stop(); error = message; muted = true; state = .error }
    private func installMemoryMonitor() {
        monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        let revision = session
        monitor?.setEventHandler { [weak self] in Task { @MainActor in guard self?.session == revision else { return }; self?.fail("Memory pressure stopped the assistant. Recording continues; unload unused models before restarting.") } }
        monitor?.resume()
    }

    var snapshot: AssistantSnapshot {
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        let memory = status == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
        peakMemory = max(peakMemory, memory)
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let used = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        let now = ProcessInfo.processInfo.systemUptime
        if now - cpuLastTime >= 0.5 { if cpuLastUsage > 0 { cpuPercent = max(0, (used - cpuLastUsage) / (now - cpuLastTime) * 100) }; cpuLastUsage = used; cpuLastTime = now }
        return .init(configuration: configuration, state: state, error: error, partial: partial, suggestion: suggestion, muted: muted,
            serviceVersion: discovery?.serviceVersion, voices: discovery?.voices ?? [], speechModels: discovery?.models ?? [], llmModels: llmModels,
            readiness: ["speech": discovery != nil, "llm": !llmModels.isEmpty, "vad": vad.capabilities.ready], transcript: transcript, metrics: metrics.snapshot,
            inputLevel: inputLevel, outputLevel: output.level, queueSeconds: output.queuedSeconds,
            inputDevices: AudioDeviceEnumerator.inputDevices().map { .init(uid: $0.uid, name: $0.name) },
            outputDevices: AudioDeviceEnumerator.outputDevices().map { .init(uid: $0.uid, name: $0.name) },
            residentMemoryMB: memory, peakResidentMemoryMB: peakMemory, processCPUPercent: cpuPercent, resources: resources.sample())
    }
}

extension AssistantConfiguration {
    func validatedForDiscovery() throws -> Self {
        var probe = self; probe.mode = .copilot; probe.sttProvider = "voicestudio"; probe.microphoneRoute = .off
        _ = try probe.validated()
        return self
    }
}
