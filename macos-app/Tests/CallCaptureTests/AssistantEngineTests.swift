import Foundation
import HummingbirdTesting
import Testing
@testable import CallCapture

@MainActor private final class AssistantGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var waiting: Bool { waiter != nil }
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func open() { waiter?.resume(); waiter = nil }
}

@MainActor private final class AssistantTestDevice: AssistantCaptureDevice {
    var isRecording = false
    var nativeBuffer: AssistantPCMQueue?
    var gate: AssistantGate?
    func startCapture(outputPath: URL?, outputDeviceUID: String?, micDeviceUID: String?, excludeOwnProcess: Bool, remoteProcessID: Int32?) async throws {
        await gate?.wait(); isRecording = true
    }
    func emergencyStop() { isRecording = false }
    func discardFailedCapture() { isRecording = false }
}

@MainActor final class AssistantTestCapture: AudioCaptureProvider {
    var capabilities = ProviderCapabilities(id: "test-capture", streaming: true, ready: true)
    var overflowed = false
    var frames: [AssistantAudioFrame] = []
    var stops = 0
    var starts = 0
    func start(outputUID: String, microphoneUID: String?, processID: Int32?) async throws { starts += 1 }
    func take() -> AssistantAudioFrame? { frames.isEmpty ? nil : frames.removeFirst() }
    func stop() async { stops += 1 }
    func emergencyStop() { stops += 1 }
}
@MainActor final class AssistantTestOutput: AudioOutputProvider {
    var capabilities = ProviderCapabilities(id: "test-output", ready: false)
    var queuedSeconds = 0.0
    var level: Float = 0
    var healthy = true
    fileprivate var drainGate: AssistantGate?
    fileprivate var startGate: AssistantGate?
    var flushes = 0
    var deviceIsAvailable: Bool { capabilities.ready && healthy }
    var frames = 0
    var generation = UUID()
    func start(deviceUID: String) async throws {
        let gate = startGate; startGate = nil
        await gate?.wait()
        if !Task.isCancelled { capabilities.ready = true }
    }
    func enqueue(_ frame: AssistantAudioFrame, generation: UUID, gain: Float) throws {
        guard generation == self.generation, capabilities.ready else { throw CancellationError() }; frames += 1
    }
    func drain(generation: UUID) async throws { await drainGate?.wait() }
    func flush(generation: UUID) { self.generation = generation; queuedSeconds = 0; flushes += 1 }
    func stop() { capabilities.ready = false }
}
@MainActor private final class AssistantTestVAD: VoiceActivityDetector {
    var capabilities = ProviderCapabilities(id: "test-vad", ready: true)
    func prepare() async throws {}
    var gate: AssistantGate?
    var probabilities: [Float] = []
    func probability(samples: [Float]) async throws -> Float { await gate?.wait(); return probabilities.isEmpty ? 0.9 : probabilities.removeFirst() }
    func reset() {}
}
@MainActor private final class AssistantTestSpeech: DiscoverableSpeechProvider {
    var capabilities = ProviderCapabilities(id: "test-speech", ready: true)
    var continuation: AsyncThrowingStream<AssistantAudioFrame, Error>.Continuation?
    var automatic = false
    var requests: [String] = []
    var languages: [String?] = []
    var discoverGate: AssistantGate?
    var version = "fixture"
    func discover() async throws -> VoiceStudioDiscovery {
        await discoverGate?.wait()
        return .init(serviceVersion: version, protocolVersion: "1.0", transcriptionPath: "/stream", models: [.init(id: "speech")], voices: [.init(id: "voice", name: "Authorized test voice")], capabilities: capabilities)
    }
    func synthesize(_ request: SpeechSynthesisRequest) -> AsyncThrowingStream<AssistantAudioFrame, Error> {
        requests.append(request.text)
        languages.append(request.language)
        return AsyncThrowingStream { continuation in
            self.continuation = continuation
            if automatic { continuation.yield(Self.frame); continuation.finish() }
        }
    }
    static var frame: AssistantAudioFrame { .init(samples: [Float](repeating: 0.1, count: 240), sampleRate: 24_000, channels: 1, source: .synthetic, timestamp: ProcessInfo.processInfo.systemUptime) }
    // Deliberately uncooperative: the orchestrator must reject a late frame itself.
    func cancel() {}
}
@MainActor private final class AssistantTestLLM: LanguageModelProvider {
    var capabilities = ProviderCapabilities(id: "test-llm", ready: true)
    var requests = 0
    var seenMessages: [AssistantMessage] = []
    var response = "A suggested reply."
    var streamError: Error?
    func models() async throws -> [AssistantModel] { [.init(id: "chat")] }
    func tokens(messages: [AssistantMessage], model: String, maxTokens: Int, contextWindow: Int) -> AsyncThrowingStream<String, Error> {
        requests += 1; seenMessages = messages
        return AsyncThrowingStream {
            $0.yield(response)
            $0.finish(throwing: streamError)
        }
    }
    func cancel() {}
}
@MainActor private final class AssistantTestRecognition: SpeechRecognitionProvider {
    var capabilities = ProviderCapabilities(id: "test-stt", ready: true)
    var continuation: AsyncThrowingStream<SpeechRecognitionEvent, Error>.Continuation?
    var startGate: AssistantGate?
    var delayedError = false
    var finishes = 0
    var sends = 0
    func start(language: String) async throws -> AsyncThrowingStream<SpeechRecognitionEvent, Error> {
        await startGate?.wait()
        if delayedError { throw AssistantError.invalid("Late disconnected handshake") }
        return AsyncThrowingStream { continuation = $0 }
    }
    func send(_ frame: AssistantAudioFrame) async throws { sends += 1 }
    func finish() async throws { finishes += 1 }
    func cancel() { continuation?.finish(); continuation = nil }
}

@MainActor @Suite("Assistant controls and isolated lifecycle") struct AssistantEngineTests {
    @available(macOS 14.2, *)
    private func fixture(vad: AssistantTestVAD? = nil, recognizers: [AssistantTestRecognition] = []) -> (AssistantController, AssistantTestCapture, AssistantTestOutput, AssistantTestSpeech, AssistantTestLLM, AssistantTestRecognition) {
        let capture = AssistantTestCapture(), output = AssistantTestOutput(), speech = AssistantTestSpeech(), llm = AssistantTestLLM(), recognition = AssistantTestRecognition()
        var remaining = recognizers
        let controller = AssistantController(capture: capture, output: output, vad: vad ?? AssistantTestVAD(),
            makeSpeech: { _, _ in speech }, makeLLM: { _, _ in llm }, makeRecognizer: { _, _, _ in remaining.isEmpty ? recognition : remaining.removeFirst() })
        return (controller, capture, output, speech, llm, recognition)
    }
    private func configuration(_ mode: AssistantMode) -> AssistantConfiguration {
        var c = AssistantConfiguration(); c.mode = mode; c.inputOutputUID = "remote"; c.outputUID = "virtual"
        c.voiceID = "voice"; c.ttsModel = "speech"; c.llmModel = "chat"; c.voiceAuthorized = true
        return c
    }
    private func eventually(timeout: Double = 2, _ test: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !test(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(test())
    }

    private func audio(_ index: Int, source: AssistantAudioSource = .remote, start: Double = ProcessInfo.processInfo.systemUptime) -> AssistantAudioFrame {
        .init(samples: Array(repeating: 0.1, count: 4096), sampleRate: 16_000, channels: 1, source: source,
              timestamp: start + Double(index) * 0.256, sampleOffset: Int64(index * 4096))
    }

    @Test func stoppedSetupCannotRestartAndOutputPrecedesCapture() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, speech, _, _) = fixture()
        defer { controller.stop() }
        var c = configuration(.sandbox); c.participantsAware = true
        controller.begin(c); controller.stop()
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.state == .stopped); #expect(capture.starts == 0)
        speech.automatic = true
        let gate = AssistantGate(); output.startGate = gate
        controller.begin(c)
        try await eventually { gate.waiting }
        controller.takeOver(); controller.pause(); controller.resume(); controller.setMuted(true)
        #expect(controller.state == .initializing); #expect(!controller.muted); #expect(capture.starts == 0)
        #expect(throws: (any Error).self) { try controller.speak("Early", approved: true) }
        gate.open()
        try await eventually { controller.state == .listening }
        #expect(capture.starts == 1)
    }

    @Test func stalledSpeechDeviceFailsSafely() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, speech, _, _) = fixture()
        await controller.start(configuration(.manual))
        try controller.speak("Approved test speech", approved: false)
        try await eventually { speech.continuation != nil }
        output.queuedSeconds = 2; output.healthy = false
        speech.continuation?.yield(AssistantTestSpeech.frame); speech.continuation?.finish()
        try await eventually { controller.state == .error }
        #expect(capture.starts == 0); #expect(!output.capabilities.ready)
    }

    @Test func connectedButStalledSpeechFailsWithinCapacityDeadline() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, speech, _, _) = fixture()
        await controller.start(configuration(.manual))
        try controller.speak("Approved test speech", approved: false)
        try await eventually { speech.continuation != nil }
        output.queuedSeconds = 2
        speech.continuation?.yield(AssistantTestSpeech.frame); speech.continuation?.finish()
        try await eventually(timeout: 5) { controller.state == .error }
        #expect(capture.starts == 0); #expect(controller.error?.contains("progress") == true)
    }

    @Test func orchestrationEventsIncludeStateAndCommittedTranscript() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, _, _, speech, _, _) = fixture()
        defer { controller.stop() }
        let events = controller.events()
        let observed = Task { () -> [String] in
            var values = [String]()
            for await event in events {
                switch event {
                case .state(let state): values.append(state.rawValue)
                case .transcript(let line): values.append(line.text)
                }
                if values.contains("Verified speech") { break }
            }
            return values
        }
        speech.automatic = true
        await controller.start(configuration(.manual))
        try controller.speak("Verified speech", approved: false)
        try await eventually { controller.transcript.last?.text == "Verified speech" }
        observed.cancel()
        let values = await observed.value
        #expect(values.first == "idle"); #expect(values.contains("listening")); #expect(values.contains("Verified speech"))
        #expect(controller.capabilities.ready)
        #expect(speech.languages == ["en"])
    }

    @Test func lateDiscoveryCannotOverwriteStartedSession() async throws {
        guard #available(macOS 14.2, *) else { return }
        let first = AssistantTestSpeech(), second = AssistantTestSpeech(), gate = AssistantGate()
        first.discoverGate = gate; second.version = "current"
        let controller = AssistantController(capture: AssistantTestCapture(), output: AssistantTestOutput(), vad: AssistantTestVAD(),
            makeSpeech: { url, _ in url.hasSuffix("/first") ? first : second }, makeLLM: { _, _ in AssistantTestLLM() })
        defer { controller.stop() }
        var old = configuration(.manual); old.speechURL += "/first"
        let probing = Task { await controller.checkProviders(old) }
        try await eventually { gate.waiting }
        await controller.start(configuration(.manual))
        gate.open(); await probing.value
        #expect(controller.state == .listening); #expect(controller.discovery?.serviceVersion == "current")
        #expect(controller.configuration.speechURL != old.speechURL)
    }

    @Test func cancelledOutputStartupCannotFlushOrReopenAnotherSession() async throws {
        guard #available(macOS 14.2, *) else { return }
        for restart in [false, true] {
            let (controller, capture, output, speech, _, _) = fixture()
            defer { controller.stop() }
            let gate = AssistantGate()
            output.startGate = gate
            controller.begin(configuration(.manual))
            try await eventually { gate.waiting }
            controller.stop()
            if restart { await controller.start(configuration(.manual)) }
            let flushes = output.flushes
            gate.open()
            try await Task.sleep(for: .milliseconds(20))
            #expect(output.flushes == flushes)
            #expect(controller.state == (restart ? .listening : .stopped))
            #expect(output.capabilities.ready == restart)
            #expect(capture.starts == 0 && speech.requests.isEmpty)
        }
    }

    @Test func lateCaptureDisposesOnlyItsOwnDevice() async throws {
        guard #available(macOS 14.2, *) else { return }
        let stale = AssistantTestDevice(), fresh = AssistantTestDevice(), gate = AssistantGate()
        stale.gate = gate
        var devices = [stale, fresh]
        let capture = NativeConversationCapture { devices.removeFirst() }
        defer { capture.emergencyStop() }
        let previous = Task { try await capture.start(outputUID: "remote", microphoneUID: nil, processID: nil) }
        try await eventually { gate.waiting }
        capture.emergencyStop()
        try await capture.start(outputUID: "remote", microphoneUID: nil, processID: nil)
        gate.open()
        await #expect(throws: (any Error).self) { try await previous.value }
        #expect(!stale.isRecording); #expect(stale.nativeBuffer == nil)
        #expect(fresh.isRecording); #expect(capture.capabilities.ready)
    }

    @Test func microphoneRoutingRequiresConfiguredRouteAndExplicitTakeover() async throws {
        guard #available(macOS 14.2, *) else { return }
        for route: MicrophoneRoute in [.off, .mix, .exclusive] {
            let (controller, capture, output, _, _, _) = fixture()
            defer { controller.stop() }
            var c = configuration(.manual); c.microphoneUID = "physical"; c.microphoneRoute = route
            await controller.start(c)
            capture.frames = [audio(0, source: .microphone)]
            try await eventually { capture.frames.isEmpty }
            #expect(output.frames == (route == .mix ? 1 : 0))
            controller.takeOver(); capture.frames = [audio(1, source: .microphone)]
            try await eventually { capture.frames.isEmpty }
            #expect(output.frames == (route == .mix ? 2 : route == .exclusive ? 1 : 0))
        }
        var c = configuration(.manual); c.inputSource = .microphone
        #expect(throws: (any Error).self) { try c.validated() }
        c.inputSource = .remote; c.microphoneRoute = .mix
        #expect(throws: (any Error).self) { try c.validated() }
        c.microphoneUID = c.outputUID
        #expect(throws: (any Error).self) { try c.validated() }
    }

    @Test func overlappingFinalsCommitInParticipantOrderAndGenerateOneReply() async throws {
        guard #available(macOS 14.2, *) else { return }
        let first = AssistantTestRecognition(), second = AssistantTestRecognition(), vad = AssistantTestVAD()
        vad.probabilities = [0.9, 0, 0.9, 0]
        let (controller, capture, _, _, llm, _) = fixture(vad: vad, recognizers: [first, second])
        defer { controller.stop() }
        var c = configuration(.copilot); c.endpointMilliseconds = 250
        await controller.start(c)
        let base = ProcessInfo.processInfo.systemUptime
        capture.frames = (0..<4).map { audio($0, start: base) }
        try await eventually { first.finishes == 1 && second.finishes == 1 }
        second.continuation?.yield(.final("second")); second.continuation?.finish()
        try await Task.sleep(for: .milliseconds(10))
        #expect(controller.transcript.isEmpty); #expect(llm.requests == 0)
        first.continuation?.yield(.final("first")); first.continuation?.finish()
        try await eventually { llm.requests == 1 }
        #expect(controller.transcript.map(\.text) == ["first", "second"])
        #expect(llm.seenMessages.filter { $0.role == "user" }.map(\.content) == ["first","second"])
    }

    @Test func suspendedVADAndHandshakeCannotReopenTakeover() async throws {
        guard #available(macOS 14.2, *) else { return }
        for delayVAD in [true, false] {
            let vad = AssistantTestVAD(), gate = AssistantGate(), provider = AssistantTestRecognition()
            if delayVAD { vad.gate = gate } else { provider.startGate = gate; provider.delayedError = true }
            let (controller, capture, _, _, llm, _) = fixture(vad: vad, recognizers: [provider])
            defer { controller.stop() }
            await controller.start(configuration(.copilot))
            capture.frames = [audio(0)]
            try await eventually { gate.waiting }
            controller.takeOver(); gate.open()
            try await Task.sleep(for: .milliseconds(10))
            #expect(controller.state == .manualTakeover); #expect(controller.error == nil)
            #expect(provider.sends == 0); #expect(llm.requests == 0)
        }
    }

    @Test func existingLiveCopilotPinsRecordingAndDetachesAtEnd() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, _, _, _, llm, _) = fixture()
        var c = configuration(.copilot); c.sttProvider = "existing-live"
        let turn = LiveTurn(id: "t", source: .system, start: 0, end: 1, text: "Recording A", language: "en")
        controller.begin(c, recordingID: "A")
        try await eventually { controller.state == .listening }
        controller.ingestRecorded(turn, sessionID: "B"); #expect(controller.transcript.isEmpty)
        controller.ingestRecorded(turn, sessionID: "A")
        try await eventually { llm.requests == 1 }
        controller.recordingChanged(nil)
        #expect(controller.state == .stopped); #expect(controller.transcript.isEmpty)
        controller.begin(c, recordingID: "B")
        try await eventually { controller.state == .listening }
        controller.ingestRecorded(turn, sessionID: "A"); #expect(controller.transcript.isEmpty)
        controller.recordingChanged("C"); #expect(controller.state == .stopped)
    }

    @Test func queuedRecordedRepliesCoalesceBeforeContactingTheProvider() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, _, _, _, llm, _) = fixture()
        defer { controller.stop() }
        var c = configuration(.copilot); c.sttProvider = "existing-live"
        controller.begin(c, recordingID: "A")
        try await eventually { controller.state == .listening }
        controller.ingestRecorded(.init(id: "first", source: .system, start: 0, end: 1, text: "First question", language: "en"), sessionID: "A")
        controller.ingestRecorded(.init(id: "second", source: .system, start: 1, end: 2, text: "Second detail", language: "en"), sessionID: "A")
        try await eventually { controller.suggestion == "A suggested reply." }
        #expect(llm.requests == 1)
        #expect(llm.seenMessages.filter { $0.role == "user" }.map(\.content) == ["First question", "Second detail"])
    }

    @Test func stopBeforeAQueuedReplyStartsMakesNoProviderRequest() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, _, _, _, llm, _) = fixture()
        var c = configuration(.copilot); c.sttProvider = "existing-live"
        controller.begin(c, recordingID: "A")
        try await eventually { controller.state == .listening }
        controller.ingestRecorded(.init(id: "first", source: .system, start: 0, end: 1, text: "Session text", language: "en"), sessionID: "A")
        controller.stop()
        try await Task.sleep(for: .milliseconds(20))
        #expect(llm.requests == 0); #expect(controller.state == .stopped)
    }

    @Test func partialTranscriptNeverGeneratesOrTransmits() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, _, llm, recognition) = fixture()
        defer { controller.stop() }
        await controller.start(configuration(.copilot))
        capture.frames = [.init(samples: [Float](repeating: 0.1, count: 4096), sampleRate: 16_000, channels: 1, source: .remote, timestamp: ProcessInfo.processInfo.systemUptime)]
        try await eventually { recognition.continuation != nil }
        recognition.continuation?.yield(.partial("Unstable hypothesis"))
        try await eventually { controller.partial == "Unstable hypothesis" }
        #expect(llm.requests == 0); #expect(output.frames == 0)
        recognition.continuation?.yield(.final("A committed participant question"))
        try await eventually { controller.suggestion == "A suggested reply." }
        #expect(llm.requests == 1); #expect(output.frames == 0)
        #expect(throws: (any Error).self) { try controller.speak("Never transmit", approved: true) }
    }

    @Test(arguments: [AssistantMode.copilot, .assisted, .sandbox])
    func tokenLimitKeepsListeningWithoutSpeakingTheIncompleteTail(mode: AssistantMode) async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, speech, llm, recognition) = fixture()
        defer { controller.stop() }
        var c = configuration(mode); c.participantsAware = mode == .sandbox
        speech.automatic = true
        llm.response = "A complete sentence. Unfinished tail"
        llm.streamError = AssistantError.responseLimitReached
        await controller.start(c)
        let stopsBeforeReply = capture.stops
        let began = ProcessInfo.processInfo.systemUptime
        capture.frames = [audio(0, start: began)]
        try await eventually { recognition.continuation != nil }
        recognition.continuation?.yield(.final("A question"))
        try await eventually { controller.error != nil }
        #expect(controller.state == .listening)
        #expect(!controller.muted && capture.stops == stopsBeforeReply)
        #expect(controller.error?.contains("token limit") == true)
        #expect(controller.suggestion == llm.response)
        #expect(!controller.transcript.contains { $0.source == .synthetic && $0.text.contains("Unfinished") })
        if mode == .sandbox {
            #expect(output.capabilities.ready)
            #expect(speech.requests == ["A complete sentence."])
        } else { #expect(speech.requests.isEmpty) }
        guard controller.state == .listening else { return }

        llm.streamError = nil; llm.response = "Recovered."
        let sent = recognition.sends
        capture.frames = [audio(1, start: began)]
        try await eventually { recognition.sends > sent }
        recognition.continuation?.yield(.final("The next question"))
        try await eventually { llm.requests == 2 && controller.state == .listening }
        #expect(controller.error == nil)
        #expect(controller.suggestion == "Recovered.")
        let rememberedReplies = llm.seenMessages.filter { $0.role == "assistant" }.map(\.content)
        #expect(rememberedReplies == (mode == .sandbox ? ["A complete sentence."] : []))
    }

    @Test func approvalAndTakeoverRejectLateSyntheticAudio() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, _, output, speech, _, _) = fixture()
        defer { controller.stop() }
        await controller.start(configuration(.assisted))
        #expect(throws: (any Error).self) { try controller.speak("Needs approval", approved: false) }
        #expect(speech.requests.isEmpty)
        try controller.speak("Approved speech", approved: true)
        try await eventually { speech.continuation != nil }
        controller.takeOver()
        speech.continuation?.yield(AssistantTestSpeech.frame); speech.continuation?.finish()
        try await Task.sleep(for: .milliseconds(20))
        #expect(output.frames == 0); #expect(controller.state == .manualTakeover)
        #expect(controller.muted)
    }

    @Test(arguments: ["en", "uk"])
    func sandboxRequiresAwarenessWithoutStartupSpeech(language: String) async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, speech, _, _) = fixture()
        defer { controller.stop() }
        await controller.start(configuration(.sandbox))
        #expect(controller.state == .error); #expect(output.frames == 0)
        speech.automatic = true
        var c = configuration(.sandbox); c.participantsAware = true; c.language = language
        await controller.start(c)
        #expect(controller.state == .listening)
        #expect(capture.starts == 1)
        #expect(speech.requests.isEmpty)
        #expect(controller.transcript.isEmpty)
        #expect(output.frames == 0)
    }

    @Test func stopAndProviderFailureStopOwnedAudio() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (controller, capture, output, speech, _, _) = fixture()
        await controller.start(configuration(.manual))
        try controller.speak("Provider failure", approved: false)
        try await eventually { speech.continuation != nil }
        speech.continuation?.finish(throwing: AssistantError.invalid("Synthetic provider failure"))
        try await eventually { controller.state == .error }
        #expect(!output.capabilities.ready); #expect(capture.stops > 0)
        #expect(controller.error?.contains("Synthetic provider failure") == true)
        controller.stop(); #expect(controller.state == .stopped)
    }
}

@Suite("Assistant audio, context and HTTP boundaries") struct AssistantBoundaryTests {
    @Test func silentSandboxOutputCannotStart() throws {
        var c = AssistantConfiguration(); c.mode = .sandbox; c.participantsAware = true
        c.voiceAuthorized = true; c.voiceID = "voice"; c.ttsModel = "speech"; c.outputUID = "virtual"
        c.gain = 0
        #expect(throws: (any Error).self) { try c.validated() }
        c.gain = 0.8
        #expect(try c.validated().gain == 0.8)
    }
    @Test func playbackBudgetDrainsNonuniformCompletionCountsExactly() throws {
        let frames = Array(repeating: 960, count: 8) + [7]
        var budget = PlaybackFrameBudget()
        for count in frames { try budget.schedule(count) }
        #expect(budget.pending == 7687)
        for count in frames.reversed() { budget.completed(count) }
        #expect(budget.pending == 0); #expect(budget.seconds == 0)
    }
    @Test func boundedNativeQueueKeepsSourcesAndOffsets() throws {
        let queue = AssistantPCMQueue(limit: 0.1)
        let frame = AssistantAudioFrame(samples: [Float](repeating: 0, count: 960), sampleRate: 24_000, channels: 1, source: .remote, timestamp: 1, sampleOffset: 42)
        #expect(queue.offer(frame)); #expect(queue.offer(frame)); #expect(!queue.offer(frame)); #expect(queue.overflowed)
        let retained = try #require(queue.take()); #expect(retained.sampleOffset == 42); #expect(retained.source == .remote)
    }
    @Test func stereoAndRateConversionRejectInvalidPCM() throws {
        let frame = AssistantAudioFrame(samples: [0.2, 0.6, -0.2, -0.6], sampleRate: 24_000, channels: 2, source: .microphone, timestamp: 0)
        #expect(try frame.mono(at: 24_000) == [0.4, -0.4])
        let invalid = AssistantAudioFrame(samples: [.nan], sampleRate: 0, channels: 0, source: .remote, timestamp: 0)
        #expect(throws: (any Error).self) { try invalid.mono(at: 16_000) }
        let tone = AssistantAudioFrame(samples: [Float](repeating: 0.1, count: 4800), sampleRate: 48_000, channels: 1, source: .remote, timestamp: 0)
        let converter = AssistantPCMConverter()
        let counts = try (0..<30).map { _ in try converter.convert(tone, to: 16_000).count }
        #expect(counts == Array(repeating: 1600, count: 30))
        let odd = AssistantAudioFrame(samples: Array(tone.samples.prefix(4096)), sampleRate: 48_000, channels: 1, source: .remote, timestamp: 0)
        let fractional = try (0..<30).map { _ in try converter.convert(odd, to: 16_000).count }
        #expect(fractional.reduce(0, +) == 40960)
    }
    @Test func ukrainianContextIsBoundedWithoutLosingSystemRole() {
        var context = RollingConversationContext(system: "System instructions", maxCharacters: 1024)
        for _ in 0..<100 { context.append(role: "user", text: String(repeating: "Українська розмова ", count: 30)) }
        #expect(context.messages.first?.role == "system")
        #expect(context.messages.reduce(0, { $0 + $1.content.utf8.count + 8 }) <= 1024)
        #expect(context.messages.count <= 33)
    }
    @Test func endDetectionAndPercentileThresholds() {
        var endpoint = EndpointTurnDetector(silenceSeconds: 0.7)
        let began = endpoint.update(speech: true, timestamp: 1)
        let premature = endpoint.update(speech: false, timestamp: 1.5)
        let ended = endpoint.update(speech: false, timestamp: 1.71)
        let duplicate = endpoint.update(speech: false, timestamp: 2)
        #expect(!began); #expect(!premature); #expect(ended); #expect(!duplicate)
        var metrics = AssistantMetrics()
        for i in 1...20 { metrics.record("test", seconds: Double(i)) }
        #expect(metrics.snapshot["test"]?.p50 == 10); #expect(metrics.snapshot["test"]?.p95 == 19); #expect(metrics.snapshot["test"]?.p99 == nil)
    }
    @Test func assistantAPIDoesNotBypassAuthenticationOrValidateLate() async throws {
        let api = SignedInAPI()
        try await api.run { client in
            let unauthenticated = try await client.execute(uri: "/api/assistant", method: .post, body: .init(string: #"{"action":"emergency-stop"}"#))
            #expect(unauthenticated.status == .unauthorized)
            let crossOrigin = try await client.execute(uri: "/api/assistant", method: .post,
                headers: [.cookie: api.cookie, .origin: "https://invalid.example"], body: .init(string: #"{"action":"start"}"#))
            #expect(crossOrigin.status == .forbidden)
            let invalid = try await api.request(client, "/api/assistant", method: .post, json: #"{"action":"start"}"#)
            #expect(invalid.status == .badRequest)
            let unknown = try await api.request(client, "/api/assistant", method: .post, json: #"{"action":"execute-shell"}"#)
            #expect(unknown.status == .badRequest)
        }
        #expect(api.backend.recordingRequests.isEmpty)
    }
}
