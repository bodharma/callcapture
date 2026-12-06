import CryptoKit
import Foundation
import Testing
@testable import CallCapture

private let fixtureDiscovery = """
{"schema":"voicestudio.speech-capabilities","protocol":"voicestudio.speech.v1","protocol_version":"1.0",
"service_version":"2.1","endpoints":{"streaming_transcription":{"path":"/speech/stream","transport":"websocket",
"protocol":"voicestudio.speech.v1"}},"stream_input":{"formats":["audio/pcm;encoding=s16le;channels=1"],"framing":"binary",
"end_control":{"type":"input_audio.end"},"sample_rate_query":"sr"},
"features":{"streaming_transcription":true,"partial_transcripts":true,"session_summary":true}}
"""

private final class ProviderFixture: URLProtocol, @unchecked Sendable {
    static let stopped = DispatchSemaphore(value: 0)
    static let overflow = DispatchSemaphore(value: 0)
    static func observed(_ signal: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: signal.wait(timeout: .now() + 3) == .success) }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let token = request.value(forHTTPHeaderField: "Authorization")
        var status = 200
        var mime = "application/json"
        var body = Data()
        var headers = [String: String]()
        if token == nil { status = 401 }
        else {
            switch url.path {
            case "/.well-known/voicestudio-speech":
                var document = fixtureDiscovery
                if token == "Bearer escape" { document = document.replacingOccurrences(of: "/speech/stream", with: "//invalid.example/ws") }
                if token == "Bearer version" { document = document.replacingOccurrences(of: "1.0", with: "2.0") }
                if token == "Bearer codec" { document = document.replacingOccurrences(of: "s16le", with: "f32le") }
                body = Data(document.utf8)
            case "/v1/models":
                body = Data(#"{"data":[{"id":"installed"},{"id":"alias","voicestudio":{"kind":"tts","alias_for_active_engine":true}},{"id":"asr","voicestudio":{"kind":"stt"}}]}"#.utf8)
                if token == "Bearer fast" { body = Data(String(decoding: body, as: UTF8.self).replacingOccurrences(of: "installed", with: "omnivoice").utf8) }
            case "/v1/audio/voices":
                body = Data(#"{"voices":[{"voice_id":"my-profile","name":"Saved voice","type":"profile","language":"en"},{"id":"default","name":"Default","type":"openai_alias"}],"engines":[{"id":"installed","available":true}]}"#.utf8)
                if token == "Bearer fast" { body = Data(String(decoding: body, as: UTF8.self).replacingOccurrences(of: "installed", with: "omnivoice").utf8) }
            case "/v1/audio/speech":
                mime = "audio/pcm"
                if token == "Bearer startup", request.timeoutInterval != 120 { status = 408 }
                if ["Bearer fast", "Bearer no-steps", "Bearer automatic"].contains(token ?? "") {
                    var data = request.httpBody ?? Data()
                    if data.isEmpty, let input = request.httpBodyStream {
                        input.open(); defer { input.close() }
                        var buffer = [UInt8](repeating: 0, count: 4096)
                        while data.count <= 65536 {
                            let count = input.read(&buffer, maxLength: buffer.count)
                            if count <= 0 { break }
                            data.append(contentsOf: buffer.prefix(count))
                        }
                    }
                    let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    if token == "Bearer fast", payload?["num_step"] as? Int != 8 { status = 422 }
                    if token == "Bearer fast", payload?["language"] as? String != "uk" { status = 422 }
                    if token == "Bearer no-steps", payload?["num_step"] != nil { status = 422 }
                    if token == "Bearer no-steps", payload?["language"] as? String != "en" { status = 422 }
                    if token == "Bearer automatic", payload?["language"] != nil || payload?["num_step"] != nil { status = 422 }
                }
                body = Data(repeating: 0, count: token == "Bearer overflow" ? 1920 * 40 : 1922)
                body[0] = 0xff
                body[1] = 0x7f
                if token == "Bearer channels" { headers["X-Audio-Channels"] = "2" }
                if token == "Bearer rate" { mime += ";rate=48000" }
                if token == "Bearer odd" { body.removeLast() }
                if token == "Bearer short" { headers["Content-Length"] = "2000" }
            case "/v1/chat/completions":
                mime = "text/event-stream"
                body = Data("data: {\"choices\":[{\"delta\":{\"content\":\"One\"}}]}\n\n".utf8)
                if token == "Bearer burst" { body = Data(String(repeating: "data: {\"choices\":[{\"delta\":{\"content\":\"One\"}}]}\n\n", count: 256).utf8) }
                if token == "Bearer limited" || token == "Bearer limited-short" {
                    let count = token == "Bearer limited" ? 256 : 16
                    body = Data(String(repeating: "data: {\"choices\":[{\"delta\":{\"content\":\"One\"}}]}\n\n", count: count).utf8)
                    body.append(contentsOf: "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n".utf8)
                }
                if token != "Bearer cut" && token != "Bearer hold" { body.append(contentsOf: "data: [DONE]\n\n".utf8) }
            default: status = 404
            }
        }
        headers["Content-Type"] = mime
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body.prefix(1))
            client?.urlProtocol(self, didLoad: body.dropFirst())
        }
        if token == "Bearer hold", url.path == "/v1/chat/completions" { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer overflow", request.url?.path == "/v1/audio/speech" { Self.overflow.signal() }
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer hold", request.url?.path == "/v1/chat/completions" { Self.stopped.signal() }
    }
}

@MainActor @Suite("Local speech and language providers")
struct LocalAIProviderTests {
    private func speech(_ scenario: String) throws -> VoiceStudioSpeechProvider {
        try VoiceStudioSpeechProvider(baseURL: "http://localhost:3900", bearer: scenario, protocolClasses: [ProviderFixture.self])
    }

    private func language(_ scenario: String) throws -> LocalLanguageModelProvider {
        try LocalLanguageModelProvider(baseURL: "http://127.0.0.1:8080", bearer: scenario, protocolClasses: [ProviderFixture.self])
    }

    private let sentence = SpeechSynthesisRequest(text: "Hello", model: "installed", voiceID: "my-profile")

    @Test func loopbackAndWebSocketOrigins() throws {
        for base in ["https://localhost:443", "http://127.123.45.67", "http://[::1]"] {
            let endpoint = try LocalProviderEndpoint(base, bearer: "native-token")
            let request = try endpoint.request("/speech/stream", websocket: true)
            #expect(["ws", "wss"].contains(request.url?.scheme))
            #expect(request.url?.query == "pcm=1&sr=16000")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer native-token")
            #expect(request.url?.host == URL(string: base)?.host)
            #expect(request.url?.port == URL(string: base)?.port)
        }
        for base in ["ftp://localhost", "http://remote.example", "http://127.0.0.1.remote.example",
                     "http://localhost@remote.example", "http://u@localhost", "http://localhost?x", "http://localhost#x",
                     "http://127.0.0.1%2f.remote.example", "http://0177.0.0.1", "http://[::2]", "http://localhost:98765432123456789012"] {
            #expect(throws: (any Error).self) { try LocalProviderEndpoint(base) }
        }
        let endpoint = try LocalProviderEndpoint("http://localhost")
        for path in ["//other.example", "ws://localhost/ws", "/x/../ws", "/%2f%2fother", "/x?sr=8000", "/x#f", "/x\\other"] {
            #expect(throws: (any Error).self) { try endpoint.request(path, websocket: true) }
        }
    }

    @Test func httpAndWebSocketRejectRedirectBeforeContactingTarget() async throws {
        // An OS-assigned IPv4 loopback port exercises URLSession's native HTTP and WebSocket redirect behavior.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                try #require(bind(listener, pointer, size) == 0)
                try #require(getsockname(listener, pointer, &size) == 0)
            }
        }
        try #require(listen(listener, 4) == 0)
        let origin = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        let received = Task.detached { () -> [String] in
            var requests = [String]()
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            while requests.count < 4, poll(&descriptor, 1, requests.count < 2 ? 5000 : 200) > 0 {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { break }
                defer { close(client) }
                var buffer = [UInt8](repeating: 0, count: 8192)
                let count = recv(client, &buffer, buffer.count, 0)
                guard count > 0 else { break }
                let line = String(decoding: buffer.prefix(count), as: UTF8.self).components(separatedBy: "\r\n")[0]
                requests.append(line.components(separatedBy: " ").dropFirst().first ?? "")
                let response = "HTTP/1.1 302 Found\r\nLocation: \(origin)/redirect-target\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                response.utf8CString.withUnsafeBufferPointer { _ = Darwin.send(client, $0.baseAddress, $0.count - 1, 0) }
            }
            return requests
        }
        let model = try LocalLanguageModelProvider(baseURL: origin)
        await #expect(throws: (any Error).self) { try await model.models() }
        let recognizer = try VoiceStudioRecognizer(baseURL: origin, transcriptionPath: "/ws")
        await #expect(throws: (any Error).self) { try await recognizer.start(language: "en") }
        #expect(await received.value == ["/v1/models", "/ws?pcm=1&sr=16000"])
    }

    @Test func discoveryAndAuthorization() async throws {
        let provider = try speech("ok")
        let result = try await provider.discover()
        #expect(result.transcriptionPath == "/speech/stream")
        #expect(result.models.map(\.id) == ["installed"])
        #expect(result.voices.map(\.id) == ["my-profile"])
        #expect(result.capabilities.ready)
        for token in ["", "escape", "version", "codec"] {
            let provider = try speech(token)
            await #expect(throws: (any Error).self) { try await provider.discover() }
            #expect(!provider.capabilities.ready)
        }
    }

    @Test func streamedSpeechFramesAndFormatFailures() async throws {
        let provider = try speech("ok")
        _ = try await provider.discover()
        var frames = [AssistantAudioFrame]()
        for try await frame in provider.synthesize(sentence) { frames.append(frame) }
        #expect(frames.map { $0.samples.count } == [960, 1])
        #expect(frames.allSatisfy { $0.channels == 1 && $0.sampleRate == 24_000 && $0.duration <= 0.04 })
        #expect(frames[0].samples[0] == Float(Int16.max) / 32768)
        for token in ["odd", "channels", "rate", "short"] {
            let provider = try speech(token)
            _ = try await provider.discover()
            await #expect(throws: (any Error).self) {
                for try await _ in provider.synthesize(sentence) {}
            }
        }
        await #expect(throws: (any Error).self) {
            for try await _ in provider.synthesize(.init(text: "Hi", model: "installed", voiceID: "default")) {}
        }
    }

    @Test func pcmBurstBackpressuresWithoutDropping() async throws {
        let provider = try speech("overflow")
        _ = try await provider.discover()
        let audio = provider.synthesize(sentence)
        var count = 0
        for try await _ in audio { count += 1; try await Task.sleep(for: .milliseconds(2)) }
        #expect(count == 40)
    }

    @Test func speechRequestAllowsBoundedColdModelStartup() async throws {
        let provider = try speech("startup")
        _ = try await provider.discover()
        var samples = 0
        for try await frame in provider.synthesize(sentence) { samples += frame.samples.count }
        #expect(samples == 961)
    }

    @Test func omnivoiceRequestsFastConversationSynthesis() async throws {
        for (scenario, model, language) in [("fast", "omnivoice", "uk"), ("no-steps", "installed", "en"), ("automatic", "installed", "auto")] {
            let provider = try speech(scenario)
            _ = try await provider.discover()
            var samples = 0
            for try await frame in provider.synthesize(.init(text: "A short spoken reply.", model: model, voiceID: "my-profile", language: language)) { samples += frame.samples.count }
            #expect(samples == 961)
        }
    }

    @Test func tokenBurstBackpressuresDuringSentencePlayback() async throws {
        let provider = try language("burst")
        var count = 0
        for try await _ in provider.tokens(messages: [.init(role: "user", content: "Short reply")], model: "installed", maxTokens: 512, contextWindow: 4096) {
            count += 1
            if count == 1 { try await Task.sleep(for: .milliseconds(30)) }
        }
        #expect(count == 256)
    }

    @Test func tokenLimitDrainsAcceptedTextBeforeReportingTheLimit() async throws {
        let provider = try language("limited")
        var count = 0
        do {
            for try await _ in provider.tokens(messages: [.init(role: "user", content: "A longer reply")], model: "installed", maxTokens: 512, contextWindow: 4096) {
                count += 1
                if count == 1 { try await Task.sleep(for: .milliseconds(30)) }
            }
            Issue.record("A token-limited reply must be identified as incomplete")
        } catch {
            #expect(error.localizedDescription.contains("token limit"))
        }
        #expect(count == 256, "Accepted tokens must not disappear while sentence playback pauses consumption")
    }

    @Test func missingDoneAfterTokenLimitIsStillATransportFailure() throws {
        var parser = LocalChatSSE()
        let payload = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n"
        do {
            for byte in payload.utf8 { _ = try parser.append(byte) }
            try parser.finish()
            Issue.record("Missing terminal marker must fail")
        } catch {
            #expect(error.localizedDescription.contains("[DONE]"))
        }
    }

    @Test func cancellationDiscardsAnAlreadyLimitedReplyQueue() async throws {
        let provider = try language("limited-short")
        var iterator = provider.tokens(messages: [.init(role: "user", content: "A reply")], model: "installed", maxTokens: 512, contextWindow: 4096).makeAsyncIterator()
        try #require(try await iterator.next() == "One")
        try await Task.sleep(for: .milliseconds(20))
        provider.cancel()
        try await Task.sleep(for: .milliseconds(10))
        do {
            _ = try await iterator.next()
            Issue.record("Cancellation must discard the remaining limited reply")
        } catch {
            #expect(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
    }

    @Test func lateTokenLimitCannotReplaceCancellationOrTransportFailure() async throws {
        let failures: [Error] = [CancellationError(), AssistantError.invalid("Transport failed")]
        for failure in failures {
            let channel = ProviderChannel<String>(limit: 2)
            try await channel.send("Must be discarded")
            await channel.finish(failure)
            await channel.finish(AssistantError.responseLimitReached)
            do {
                _ = try await channel.next()
                Issue.record("A late limit must not revive a failed stream")
            } catch {
                if failure is CancellationError { #expect(error is CancellationError) }
                else { #expect(error.localizedDescription == "Transport failed") }
            }
        }
    }

    @Test func primarySessionSummaryOnly() throws {
        func event(_ payload: String, id: String = "a") -> Data {
            Data("{\"protocol\":\"voicestudio.speech.v1\",\"session_id\":\"\(id)\",\(payload)}".utf8)
        }
        var parser = VoiceStudioTranscript()
        let ready = event(#""type":"session.started","input_format":"audio/pcm;encoding=s16le;channels=1","sample_rate":16000"#)
        guard case .ready? = try parser.parse(ready, inputEnded: false) else { Issue.record("Missing session handshake"); return }
        let partial = #""type":"partial","text":"draft""#
        #expect(throws: (any Error).self) { try parser.parse(event(partial, id: "other"), inputEnded: false) }
        guard case .partial("draft")? = try parser.parse(event(partial), inputEnded: false) else { Issue.record("Missing partial"); return }
        #expect(try parser.parse(event(#""type":"final","final_kind":"utterance","text":"early""#), inputEnded: false) == nil)
        let final = event(#""type":"final","final_kind":"summary","text":"committed""#)
        #expect(throws: (any Error).self) { try parser.parse(final, inputEnded: false) }
        guard case .final("committed")? = try parser.parse(final, inputEnded: true) else { Issue.record("Missing final"); return }
        #expect(throws: (any Error).self) { try parser.parse(final, inputEnded: true) }
    }

    @Test func transcriptionLicenceFailureIsActionableWithoutEchoingBackendText() throws {
        var parser = VoiceStudioTranscript()
        _ = try parser.parse(Data(#"{"protocol":"voicestudio.speech.v1","session_id":"a","type":"session.started","input_format":"audio/pcm;encoding=s16le;channels=1","sample_rate":16000}"#.utf8), inputEnded: false)
        do {
            _ = try parser.parse(Data(#"{"protocol":"voicestudio.speech.v1","session_id":"a","type":"error","code":"model_licence_required","message":"untrusted backend detail"}"#.utf8), inputEnded: false)
            Issue.record("Expected the model licence rejection")
        } catch {
            #expect(error.localizedDescription.contains("Model Catalogue"))
            #expect(error.localizedDescription.contains("licence"))
            #expect(!error.localizedDescription.contains("untrusted backend detail"))
        }
    }

    @Test func transcriptionRejectionSurvivesConcurrentSendAndFinish() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                try #require(bind(listener, pointer, size) == 0)
                try #require(getsockname(listener, pointer, &size) == 0)
            }
        }
        try #require(listen(listener, 8) == 0)
        let server = Task.detached { () -> Int in
            func frame(_ text: String) -> Data {
                let bytes = Data(text.utf8)
                var result = Data([0x81])
                if bytes.count < 126 { result.append(UInt8(bytes.count)) }
                else { result.append(contentsOf: [126, UInt8(bytes.count >> 8), UInt8(bytes.count & 255)]) }
                result.append(bytes)
                return result
            }
            var served = 0
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            while served < 6, poll(&descriptor, 1, 5000) > 0 {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { break }
                defer { close(client) }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                var noSignal: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
                var request = Data()
                var bytes = [UInt8](repeating: 0, count: 4096)
                while request.count < 8192, request.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let count = recv(client, &bytes, bytes.count, 0)
                    if count <= 0 { break }
                    request.append(contentsOf: bytes.prefix(count))
                }
                let headers = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
                guard let keyLine = headers.first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }),
                      let key = keyLine.split(separator: ":", maxSplits: 1).last else { break }
                let digest = Insecure.SHA1.hash(data: Data((key.trimmingCharacters(in: .whitespaces) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                var response = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n".utf8)
                response.append(frame(#"{"protocol":"voicestudio.speech.v1","session_id":"fixture","type":"session.started","input_format":"audio/pcm;encoding=s16le;channels=1","sample_rate":16000}"#))
                response.append(frame(#"{"protocol":"voicestudio.speech.v1","session_id":"fixture","type":"error","code":"model_licence_required"}"#))
                response.withUnsafeBytes { buffer in
                    var offset = 0
                    while offset < buffer.count {
                        let count = Darwin.send(client, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                        if count <= 0 { break }
                        offset += count
                    }
                }
                // Keep the transport open until the client has processed the rejection and closed it.
                while recv(client, &bytes, bytes.count, 0) > 0 {}
                served += 1
            }
            return served
        }
        let recognizer = try VoiceStudioRecognizer(baseURL: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")
        defer { recognizer.cancel() }
        for attempt in 0..<6 {
            let events = try await recognizer.start(language: "en")
            defer { withExtendedLifetime(events) {} }
            do {
                if attempt.isMultiple(of: 2) {
                    for _ in 0..<128 {
                        try await recognizer.send(.init(samples: [Float](repeating: 0, count: 512), sampleRate: 16_000, channels: 1, source: .remote, timestamp: 0, sampleOffset: 0))
                    }
                }
                try await recognizer.finish()
                Issue.record("Expected the server's licence rejection")
            } catch {
                #expect(error.localizedDescription.contains("Model Catalogue"))
            }
        }
        recognizer.cancel()
        #expect(await server.value == 6)
    }

    @Test func completionRequiresDoneAndCancellationStopsTransport() async throws {
        for token in ["ok", "cut", "hold"] {
            let provider = try language(token)
            #expect(try await !provider.models().isEmpty)
            let stream = provider.tokens(messages: [.init(role: "user", content: "Hello")], model: "installed", maxTokens: 80, contextWindow: 4096)
            var iterator = stream.makeAsyncIterator()
            #expect(try await iterator.next() == "One")
            if token == "hold" { provider.cancel() }
            if token == "ok" {
                #expect(try await iterator.next() == nil)
            } else {
                await #expect(throws: (any Error).self) { try await iterator.next() }
            }
            if token == "hold" { #expect(await ProviderFixture.observed(ProviderFixture.stopped)) }
        }
    }

    @Test func invalidContextRejectedBeforeRequest() async throws {
        let provider = try language("ok")
        let tooLong = AssistantMessage(role: "user", content: String(repeating: "🐈", count: 240))
        await #expect(throws: (any Error).self) {
            for try await _ in provider.tokens(messages: [tooLong], model: "installed", maxTokens: 160, contextWindow: 1024) {}
        }
    }

    @Test func chatIgnoresReasoningAndRejectsToolsAndOversize() throws {
        func parse(_ input: String) throws -> [String] {
            var parser = LocalChatSSE()
            let tokens = try input.utf8.compactMap { try parser.append($0) }
            try parser.finish()
            return tokens
        }
        let hidden = #"data: {"choices":[{"delta":{"reasoning_content":"hidden"}}]}"# + "\r\n\r\n"
        let visible = #"data: {"choices":[{"delta":{"content":"visible"}}]}"# + "\r\n\r\n"
        #expect(try parse(hidden + visible + "data: [DONE]") == ["visible"])
        let tool = #"data: {"choices":[{"delta":{"tool_calls":[{}]}}]}"#
        #expect(throws: (any Error).self) { try parse(tool + "\n\ndata: [DONE]\n\n") }
        let limitedTool = #"data: {"choices":[{"delta":{"tool_calls":[{}]},"finish_reason":"length"}]}"#
        #expect(throws: (any Error).self) { try parse(limitedTool + "\n\ndata: [DONE]\n\n") }
        #expect(throws: (any Error).self) { try parse(String(repeating: "x", count: 65_537)) }
        #expect(throws: (any Error).self) { try parse(visible) }
    }
}
