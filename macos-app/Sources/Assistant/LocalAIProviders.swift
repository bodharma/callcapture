import Foundation

private let speechProtocol = "voicestudio.speech.v1"
private let pcmInput = "audio/pcm;encoding=s16le;channels=1"
private typealias Object = [String: Any]

private func invalid(_ message: String) -> AssistantError { .invalid(message) }

private func object(_ data: Data) throws -> Object {
    guard let value = try JSONSerialization.jsonObject(with: data) as? Object else {
        throw invalid("Expected a JSON object from the local provider.")
    }
    return value
}

private func identifier(_ value: String?) -> Bool {
    guard let value else { return false }
    return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 512
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct LocalProviderEndpoint {
    private let base: URLComponents
    private let bearer: String

    init(_ string: String, bearer: String = "") throws {
        guard let url = URLComponents(string: string), ["http", "https"].contains(url.scheme?.lowercased()),
              let host = url.percentEncodedHost?.lowercased(), Self.loopback(host), url.user == nil,
              url.password == nil, url.query == nil, url.fragment == nil, url.rangeOfPort == nil || url.port != nil,
              (1...65535).contains(url.port ?? 80),
              url.path.isEmpty || Self.validPath(url.percentEncodedPath),
              bearer.utf8.count <= 8192, bearer.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw invalid("Use a loopback HTTP service URL and a valid bearer token.")
        }
        base = url
        self.bearer = bearer
    }

    private static func loopback(_ host: String) -> Bool {
        if ["localhost", "[::1]", "[0:0:0:0:0:0:0:1]"].contains(host) { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.first == "127" && parts.allSatisfy {
            guard let n = UInt8($0) else { return false }
            return String(n) == $0
        }
    }

    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("//")
            && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            && path.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
                || (48...57).contains($0) || [45, 46, 47, 95, 126].contains($0) }
    }

    func request(_ path: String, modelAPI: Bool = false, websocket: Bool = false) throws -> URLRequest {
        guard Self.validPath(path) else { throw invalid("Invalid local provider endpoint path.") }
        var parts = base
        let root = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !modelAPI && !root.isEmpty { throw invalid("Use the VoiceStudio origin without an API path.") }
        parts.path = modelAPI ? "/" + (root.isEmpty ? "v1" : root) + path : path
        if websocket {
            parts.scheme = base.scheme?.lowercased() == "https" ? "wss" : "ws"
            parts.queryItems = [URLQueryItem(name: "pcm", value: "1"), URLQueryItem(name: "sr", value: "16000")]
        }
        guard let url = parts.url else { throw invalid("Invalid local provider URL.") }
        var request = URLRequest(url: url)
        if !bearer.isEmpty { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        return request
    }
}

private func ephemeralSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                       "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 120
    if let protocolClasses { config.protocolClasses = protocolClasses }
    return URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
}

private func post(_ request: URLRequest, json: Object, accept: String) throws -> URLRequest {
    var request = request
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: json)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(accept, forHTTPHeaderField: "Accept")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
}

private func checked(_ response: URLResponse, for request: URLRequest, mime: String) throws -> HTTPURLResponse {
    guard let response = response as? HTTPURLResponse, response.url == request.url else {
        throw invalid("Unexpected local provider response origin.")
    }
    guard response.statusCode == 200 else { throw invalid("Local provider returned HTTP \(response.statusCode).") }
    guard response.mimeType?.lowercased() == mime else { throw invalid("Local provider returned an unexpected content type.") }
    return response
}

private func readObject(_ request: URLRequest, protocolClasses: [AnyClass]?) async throws -> Object {
    let session = ephemeralSession(protocolClasses: protocolClasses)
    defer { session.invalidateAndCancel() }
    return try await withTaskCancellationHandler {
        let (bytes, response) = try await session.bytes(for: request)
        _ = try checked(response, for: request, mime: "application/json")
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1_048_576 else { throw invalid("Provider metadata exceeds 1 MiB.") }
            data.append(byte)
        }
        return try object(data)
    } onCancel: { session.invalidateAndCancel() }
}

private func parseModels(_ value: Object, speech: Bool) throws -> [AssistantModel] {
    guard let rows = value["data"] as? [Object] else { throw invalid("Invalid local model list.") }
    return try rows.compactMap { row in
        if speech, let info = row["voicestudio"] as? Object,
           info["kind"] as? String != "tts" || info["alias_for_active_engine"] as? Bool == true { return nil }
        guard let id = row["id"] as? String, identifier(id) else { throw invalid("Invalid model ID.") }
        return AssistantModel(id: id)
    }
}

private func emit<E>(_ value: E, into output: AsyncThrowingStream<E, Error>.Continuation) throws {
    switch output.yield(value) {
    case .enqueued: break
    case .dropped: throw invalid("Provider output queue overflow. Restart the turn.")
    default: throw CancellationError()
    }
}

actor ProviderChannel<E: Sendable> {
    private var values: [E] = []
    private var reader: CheckedContinuation<E?, Error>?
    private var writer: CheckedContinuation<Void, Error>?
    private var ended = false
    private var failure: Error?
    let limit: Int
    init(limit: Int) { self.limit = limit }
    func send(_ value: E) async throws {
        if values.count >= limit {
            try await withCheckedThrowingContinuation { writer = $0 }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        guard !ended else { throw CancellationError() }
        if let reader { self.reader = nil; reader.resume(returning: value) }
        else { values.append(value) }
    }
    func next() async throws -> E? {
        if !values.isEmpty {
            let value = values.removeFirst()
            let writer = writer; self.writer = nil; writer?.resume()
            return value
        }
        if let failure { throw failure }
        if ended { return nil }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }
    func finish(_ error: Error? = nil) {
        // Cancellation can still discard buffered output after the producer finishes.
        guard !ended || error is CancellationError else { return }
        ended = true; failure = error
        if let error {
            // A normal token limit drains accepted text; cancellation and faults discard it.
            switch error {
            case AssistantError.responseLimitReached: break
            default: values.removeAll()
            }
            reader?.resume(throwing: error)
        }
        else { reader?.resume(returning: nil) }
        reader = nil
        writer?.resume(throwing: error ?? CancellationError()); writer = nil
    }
}

private final class ProviderStreamLifetime: @unchecked Sendable {
    let cancel: @Sendable () -> Void
    init(_ cancel: @escaping @Sendable () -> Void) { self.cancel = cancel }
    deinit { cancel() }
}

// Backpressure pauses network consumption while the device plays; no PCM is discarded.
private func httpStream<E: Sendable>(protocolClasses: [AnyClass]?, limit: Int,
                           produce: @escaping @Sendable (URLSession, @escaping @Sendable (E) async throws -> Void) async throws -> Void)
    -> (AsyncThrowingStream<E, Error>, @Sendable () -> Void) {
    let session = ephemeralSession(protocolClasses: protocolClasses)
    let channel = ProviderChannel<E>(limit: limit)
    let producer = Task.detached {
        defer { session.invalidateAndCancel() }
        do {
            try Task.checkCancellation()
            try await produce(session, { try await channel.send($0) })
            await channel.finish()
        } catch { await channel.finish(error) }
    }
    let cancel: @Sendable () -> Void = {
        session.invalidateAndCancel()
        producer.cancel()
        Task { await channel.finish(CancellationError()) }
    }
    let lifetime = ProviderStreamLifetime(cancel)
    let stream = AsyncThrowingStream<E, Error>(unfolding: {
        _ = lifetime
        return try await withTaskCancellationHandler { try await channel.next() } onCancel: { cancel() }
    })
    return (stream, cancel)
}

struct VoiceStudioPCM {
    fileprivate static func validate(_ response: HTTPURLResponse) throws {
        func normalize(_ value: String) -> String {
            value.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t")).lowercased()
        }
        func validate(_ key: String, _ raw: String) throws {
            let value = normalize(raw)
            let allowed: [String]
            switch key {
            case "sr", "rate", "sample-rate", "samplerate", "sample_rate", "rate-hz", "sample-rate-hz", "sample_rate_hz": allowed = ["24000"]
            case "channels", "channel-count", "channel_count": allowed = ["1", "mono"]
            case "format", "encoding", "sample-format", "sample_format": allowed = ["s16le", "pcm_s16le", "pcm-s16le"]
            case "bit-depth", "bits-per-sample": allowed = ["16"]
            case "endianness": allowed = ["little", "le", "little-endian"]
            default: return
            }
            guard allowed.contains(value) else { throw invalid("Incompatible VoiceStudio PCM \(key).") }
        }
        let type = response.value(forHTTPHeaderField: "Content-Type") ?? ""
        for item in type.split(separator: ";").dropFirst() {
            let pair = item.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { throw invalid("Invalid PCM content type.") }
            try validate(normalize(String(pair[0])), String(pair[1]))
        }
        for (name, value) in response.allHeaderFields {
            let key = String(describing: name).lowercased()
            try validate(key, String(describing: value))
            for prefix in ["x-audio-", "x-pcm-", "x-"] where key.hasPrefix(prefix) {
                try validate(String(key.dropFirst(prefix.count)), String(describing: value))
            }
        }
    }

    private var bytes = [UInt8]()
    private(set) var total = 0

    mutating func append(_ byte: UInt8) throws -> AssistantAudioFrame? {
        total += 1
        guard total <= 120 * 24_000 * 2 else { throw invalid("VoiceStudio audio exceeds two minutes.") }
        bytes.append(byte)
        return bytes.count == 1_920 ? frame() : nil
    }

    mutating func finish() throws -> AssistantAudioFrame? {
        guard total > 0, bytes.count.isMultiple(of: 2) else { throw invalid("Incomplete VoiceStudio PCM sample.") }
        return bytes.isEmpty ? nil : frame()
    }

    private mutating func frame() -> AssistantAudioFrame {
        let samples = stride(from: 0, to: bytes.count, by: 2).map { i in
            Float(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8)) / 32768
        }
        bytes.removeAll(keepingCapacity: true)
        return AssistantAudioFrame(samples: samples, sampleRate: 24_000, channels: 1, source: .synthetic,
                                   timestamp: ProcessInfo.processInfo.systemUptime)
    }
}

@MainActor final class VoiceStudioSpeechProvider: DiscoverableSpeechProvider {
    private let endpoint: LocalProviderEndpoint
    private let protocolClasses: [AnyClass]?
    private var stopStream: (@Sendable () -> Void)?
    private var voiceIDs = Set<String>()
    private(set) var capabilities = ProviderCapabilities(id: "voicestudio-tts", sampleRates: [24_000], streaming: true)

    init(baseURL: String, bearer: String = "", protocolClasses: [AnyClass]? = nil) throws {
        endpoint = try LocalProviderEndpoint(baseURL, bearer: bearer)
        _ = try endpoint.request("/v1/audio/speech")
        self.protocolClasses = protocolClasses
    }

    func discover() async throws -> VoiceStudioDiscovery {
        capabilities.ready = false
        capabilities.modelIDs = []
        voiceIDs.removeAll()
        let info = try await readObject(endpoint.request("/.well-known/voicestudio-speech"), protocolClasses: protocolClasses)
        guard info["schema"] as? String == "voicestudio.speech-capabilities", info["protocol"] as? String == speechProtocol,
              info["protocol_version"] as? String == "1.0", let version = info["service_version"] as? String, identifier(version),
              let route = (info["endpoints"] as? Object)?["streaming_transcription"] as? Object,
              route["transport"] as? String == "websocket", route["protocol"] as? String == speechProtocol,
              let path = route["path"] as? String,
              let input = info["stream_input"] as? Object, input["framing"] as? String == "binary",
              (input["formats"] as? [String])?.contains(pcmInput) == true, input["sample_rate_query"] as? String == "sr",
              (input["end_control"] as? Object)?["type"] as? String == "input_audio.end",
              let features = info["features"] as? [String: Bool], features["streaming_transcription"] == true,
              features["partial_transcripts"] == true, features["session_summary"] == true else {
            throw invalid("VoiceStudio discovery does not support the required speech v1.0 PCM contract.")
        }
        _ = try endpoint.request(path, websocket: true)
        let modelData = try await readObject(endpoint.request("/v1/models"), protocolClasses: protocolClasses)
        let voiceData = try await readObject(endpoint.request("/v1/audio/voices"), protocolClasses: protocolClasses)
        guard let rows = voiceData["voices"] as? [Object], let engines = voiceData["engines"] as? [Object] else {
            throw invalid("Invalid VoiceStudio voice or engine list.")
        }
        let advertised = try parseModels(modelData, speech: true)
        let available = Set(engines.filter { $0["available"] as? Bool == true }.compactMap { $0["id"] as? String })
        let models = advertised.filter { engines.isEmpty || available.contains($0.id) }
        let voices: [AssistantVoice] = try rows.filter { $0["type"] as? String == "profile" }.map { row in
            guard let id = (row["voice_id"] ?? row["id"]) as? String, identifier(id),
                  let name = row["name"] as? String, identifier(name) else { throw invalid("Invalid VoiceStudio profile.") }
            return AssistantVoice(id: id, name: name, language: row["language"] as? String)
        }
        capabilities.modelIDs = models.map(\.id)
        capabilities.languages = Set(voices.compactMap(\.language)).sorted()
        capabilities.ready = !models.isEmpty && !voices.isEmpty
        voiceIDs = Set(voices.map(\.id))
        return VoiceStudioDiscovery(serviceVersion: version, protocolVersion: "1.0", transcriptionPath: path,
                                    models: models, voices: voices, capabilities: capabilities)
    }

    func synthesize(_ request: SpeechSynthesisRequest) -> AsyncThrowingStream<AssistantAudioFrame, Error> {
        cancel()
        do {
            guard capabilities.modelIDs.contains(request.model), voiceIDs.contains(request.voiceID),
                  !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, request.text.unicodeScalars.count <= 4096,
                  request.language.map({ identifier($0) && $0.utf8.count <= 64 }) ?? true else {
                throw invalid("Select a discovered speech model and voice profile, and provide bounded speech text.")
            }
            var payload: Object = ["model": request.model, "voice": request.voiceID,
                "input": request.text, "response_format": "pcm", "stream_format": "audio"]
            // OmniVoice's fast preset avoids inheriting the studio-quality global setting.
            if request.model == "omnivoice" { payload["num_step"] = 8 }
            if let language = request.language, language.lowercased() != "auto" { payload["language"] = language }
            var http = try post(endpoint.request("/v1/audio/speech"), json: payload, accept: "audio/pcm")
            // Cold local model loading precedes PCM; retain the existing 120-second resource ceiling.
            http.timeoutInterval = 120
            let (stream, stop): (AsyncThrowingStream<AssistantAudioFrame, Error>, @Sendable () -> Void) =
                httpStream(protocolClasses: protocolClasses, limit: 32) { session, output in
                    let (bytes, response) = try await session.bytes(for: http)
                    let headers = try checked(response, for: http, mime: "audio/pcm")
                    try VoiceStudioPCM.validate(headers)
                    guard headers.expectedContentLength <= 120 * 24_000 * 2,
                          [nil, "identity"].contains(headers.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()) else {
                        throw invalid("Unsupported VoiceStudio PCM length or transfer encoding.")
                    }
                    var pcm = VoiceStudioPCM()
                    for try await byte in bytes {
                        if let frame = try pcm.append(byte) { try await output(frame) }
                    }
                    guard headers.expectedContentLength < 0 || headers.expectedContentLength == pcm.total else {
                        throw invalid("Incomplete VoiceStudio PCM response.")
                    }
                    if let frame = try pcm.finish() { try await output(frame) }
                }
            stopStream = stop
            return stream
        } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }

    func cancel() { stopStream?(); stopStream = nil }
}

struct VoiceStudioTranscript {
    private var sessionID: String?
    private(set) var summarized = false

    mutating func parse(_ data: Data, inputEnded: Bool) throws -> SpeechRecognitionEvent? {
        guard data.count <= 131_072 else { throw invalid("Speech event exceeds 128 KiB.") }
        let message = try object(data)
        guard message["protocol"] as? String == speechProtocol, let id = message["session_id"] as? String,
              identifier(id), let type = message["type"] as? String else { throw invalid("Invalid VoiceStudio session metadata.") }
        guard let sessionID else {
            guard type == "session.started", message["input_format"] as? String == pcmInput,
                  message["sample_rate"] as? Int == 16_000 else { throw invalid("VoiceStudio did not negotiate signed 16 kHz mono PCM.") }
            self.sessionID = id
            return .ready
        }
        guard id == sessionID, !summarized else { throw invalid("Unexpected VoiceStudio session or duplicate summary.") }
        switch type {
        case "status": return nil
        case "error":
            if message["code"] as? String == "model_licence_required" {
                throw invalid("The selected ASR model requires licence acceptance. Review its terms in VoiceStudio's Model Catalogue before retrying.")
            }
            throw invalid("VoiceStudio reported a transcription error. Check the selected local ASR model.")
        case "partial", "final":
            guard let text = message["text"] as? String, text.utf8.count <= 32_768 else { throw invalid("Invalid transcript text.") }
            if type == "partial" { return .partial(text) }
            if message["final_kind"] as? String == "utterance" { return nil }
            guard message["final_kind"] as? String == "summary", inputEnded else { throw invalid("Unexpected transcription final.") }
            summarized = true
            return .final(text)
        default: throw invalid("Unsupported VoiceStudio transcription event.")
        }
    }
}

private func receive(_ socket: URLSessionWebSocketTask) async throws -> Data {
    switch try await socket.receive() {
    case .string(let value): return Data(value.utf8)
    default: throw invalid("Expected a VoiceStudio WebSocket text frame.")
    }
}

@MainActor final class VoiceStudioRecognizer: SpeechRecognitionProvider {
    private let request: URLRequest
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Error>?
    private var streamFailure: Error?
    private var converter = AssistantPCMConverter()
    private var inputEnded = false
    private(set) var capabilities = ProviderCapabilities(id: "voicestudio-stt", sampleRates: [16_000], streaming: true)

    init(baseURL: String, bearer: String = "", transcriptionPath: String = "/v1/audio/transcriptions/stream") throws {
        request = try LocalProviderEndpoint(baseURL, bearer: bearer).request(transcriptionPath, websocket: true)
    }

    // Closing the socket interrupts a blocked native receive or send, including during the handshake.
    private func deadline(_ socket: URLSessionWebSocketTask, after delay: Duration = .seconds(15)) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: delay) } catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func failure(_ fallback: Error, socket: URLSessionWebSocketTask, reader: Task<Void, Error>) async -> Error {
        guard self.socket === socket, !Task.isCancelled else { return CancellationError() }
        // Give an already-arriving protocol rejection precedence over its transport close.
        let timeout = deadline(socket, after: .milliseconds(250))
        defer { timeout.cancel() }
        await withTaskCancellationHandler {
            _ = try? await reader.value
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
        guard self.socket === socket, !Task.isCancelled else { return CancellationError() }
        return streamFailure ?? fallback
    }

    func start(language: String) async throws -> AsyncThrowingStream<SpeechRecognitionEvent, Error> {
        cancel()
        let session = ephemeralSession()
        let socket = session.webSocketTask(with: request)
        self.session = session
        self.socket = socket
        inputEnded = false
        converter = AssistantPCMConverter()
        socket.maximumMessageSize = 131_072
        socket.resume()
        let timeout = deadline(socket)
        defer { timeout.cancel() }
        do {
            var parser = VoiceStudioTranscript()
            let first = try await withTaskCancellationHandler { try await receive(socket) } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
            }
            guard self.socket === socket, case .ready? = try parser.parse(first, inputEnded: false) else { throw CancellationError() }
            capabilities.ready = true
            let (events, output) = AsyncThrowingStream<SpeechRecognitionEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(32))
            try emit(.ready, into: output)
            reader = Task { [weak self] in
                defer {
                    session.invalidateAndCancel()
                    if self?.socket === socket { self?.capabilities.ready = false }
                }
                do {
                    while !parser.summarized {
                        let data = try await receive(socket)
                        guard self?.socket === socket else { throw CancellationError() }
                        if let event = try parser.parse(data, inputEnded: self?.inputEnded == true) { try emit(event, into: output) }
                    }
                    socket.cancel(with: .normalClosure, reason: nil)
                    output.finish()
                } catch {
                    if self?.socket === socket { self?.streamFailure = error }
                    socket.cancel(with: .goingAway, reason: nil)
                    output.finish(throwing: error)
                    throw error
                }
            }
            output.onTermination = { _ in socket.cancel(with: .goingAway, reason: nil) }
            return events
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw error
        }
    }

    func send(_ frame: AssistantAudioFrame) async throws {
        if let streamFailure { throw streamFailure }
        guard let socket, let reader, capabilities.ready, !inputEnded else { throw invalid("Start transcription before sending PCM.") }
        let values = try converter.convert(frame, to: 16_000)
        guard !values.isEmpty else { return }
        var pcm = Data(capacity: values.count * 2)
        for value in values {
            let sample = UInt16(bitPattern: Int16(clamping: Int((min(1, max(-1, value)) * 32768).rounded())))
            pcm.append(UInt8(truncatingIfNeeded: sample))
            pcm.append(UInt8(truncatingIfNeeded: sample >> 8))
        }
        do {
            try await withTaskCancellationHandler { try await socket.send(.data(pcm)) } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
            }
        } catch {
            throw await failure(error, socket: socket, reader: reader)
        }
    }

    func finish() async throws {
        if let streamFailure { throw streamFailure }
        guard let socket, let reader else { throw invalid("Transcription has no open session.") }
        let timeout = deadline(socket)
        defer { timeout.cancel() }
        do {
            try await withTaskCancellationHandler {
                if !inputEnded {
                    inputEnded = true
                    try await socket.send(.string("{\"type\":\"input_audio.end\"}"))
                }
                try await reader.value
            } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
        } catch {
            throw await failure(error, socket: socket, reader: reader)
        }
    }

    func cancel() {
        streamFailure = nil
        capabilities.ready = false
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        reader?.cancel()
        reader = nil
    }
}

struct LocalChatSSE {
    private var line = Data()
    private var fields = Data()
    private var totalBytes = 0
    private var outputBytes = 0
    private var tokenLimited = false
    private(set) var done = false

    mutating func append(_ byte: UInt8) throws -> String? {
        totalBytes += 1
        guard totalBytes <= 4_194_304 else { throw invalid("LLM stream exceeds 4 MiB.") }
        if byte == 10 {
            if line.last == 13 { line.removeLast() }
            return try readLine()
        }
        guard line.count < 65_536 else { throw invalid("LLM SSE line exceeds 64 KiB.") }
        line.append(byte)
        return nil
    }

    private mutating func readLine() throws -> String? {
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty { return try dispatch() }
        if line.starts(with: "data:".utf8) {
            var value = line.dropFirst(5)
            if value.first == 32 { value = value.dropFirst() }
            guard fields.count + value.count + 1 <= 131_072 else { throw invalid("LLM SSE event exceeds 128 KiB.") }
            fields.append(contentsOf: value)
            fields.append(10)
        } else if line.starts(with: "event: error".utf8) {
            throw invalid("Local LLM reported a stream error.")
        }
        return nil
    }

    private mutating func dispatch() throws -> String? {
        guard !fields.isEmpty else { return nil }
        fields.removeLast()
        defer { fields.removeAll(keepingCapacity: true) }
        if fields.elementsEqual("[DONE]".utf8) { done = true; return nil }
        let event = try object(fields)
        guard event["error"] == nil, let choices = event["choices"] as? [Object] else { throw invalid("Invalid LLM response.") }
        if choices.isEmpty { return nil } // OpenAI-compatible providers can emit a final usage event.
        guard choices.count == 1, let choice = choices.first, let delta = choice["delta"] as? Object else {
            throw invalid("Expected one local LLM response.")
        }
        let reason = choice["finish_reason"] as? String
        guard (reason == nil || reason == "stop" || reason == "length"), delta["tool_calls"] == nil, delta["function_call"] == nil else {
            throw invalid("Local LLM returned an incomplete reply or requested a tool.")
        }
        if reason == "length" { tokenLimited = true }
        guard let content = delta["content"], !(content is NSNull) else { return nil }
        guard let text = content as? String, text.utf8.count <= 16_384 else { throw invalid("Invalid LLM token.") }
        outputBytes += text.utf8.count
        guard outputBytes <= 65_536 else { throw invalid("LLM reply exceeds 64 KiB.") }
        return text.isEmpty ? nil : text
    }

    mutating func finish() throws {
        if !line.isEmpty { _ = try readLine() }
        // An explicit terminal marker is authoritative even when the final blank line was omitted.
        if !fields.isEmpty { _ = try dispatch() }
        guard done else { throw invalid("Local LLM stream ended before [DONE].") }
        if tokenLimited { throw AssistantError.responseLimitReached }
    }
}

@MainActor final class LocalLanguageModelProvider: LanguageModelProvider {
    private let endpoint: LocalProviderEndpoint
    private let protocolClasses: [AnyClass]?
    private var stopStream: (@Sendable () -> Void)?
    private(set) var capabilities = ProviderCapabilities(id: "local-openai", streaming: true)

    init(baseURL: String, bearer: String = "", protocolClasses: [AnyClass]? = nil) throws {
        endpoint = try LocalProviderEndpoint(baseURL, bearer: bearer)
        self.protocolClasses = protocolClasses
    }

    func models() async throws -> [AssistantModel] {
        capabilities.ready = false
        capabilities.modelIDs = []
        let response = try await readObject(endpoint.request("/models", modelAPI: true), protocolClasses: protocolClasses)
        let models = try parseModels(response, speech: false)
        capabilities.modelIDs = models.map(\.id)
        capabilities.ready = !models.isEmpty
        return models
    }

    func tokens(messages: [AssistantMessage], model: String, maxTokens: Int, contextWindow: Int) -> AsyncThrowingStream<String, Error> {
        cancel()
        do {
            guard identifier(model), (256...131_072).contains(contextWindow), (1...4096).contains(maxTokens),
                  maxTokens < contextWindow, (1...128).contains(messages.count),
                  messages.allSatisfy({ ["system", "user", "assistant"].contains($0.role) && $0.content.utf8.count <= 65_536 }),
                  messages.reduce(0, { $0 + $1.content.utf8.count + 8 }) <= contextWindow - maxTokens else {
                throw invalid("Invalid model, messages or local context budget.")
            }
            let http = try post(endpoint.request("/chat/completions", modelAPI: true), json: [
                "model": model, "stream": true, "max_tokens": maxTokens, "temperature": 0.3,
                "messages": messages.map { ["role": $0.role, "content": $0.content] }
            ], accept: "text/event-stream")
            let (stream, stop): (AsyncThrowingStream<String, Error>, @Sendable () -> Void) =
                httpStream(protocolClasses: protocolClasses, limit: 128) { session, output in
                    let (bytes, response) = try await session.bytes(for: http)
                    _ = try checked(response, for: http, mime: "text/event-stream")
                    var parser = LocalChatSSE()
                    for try await byte in bytes {
                        if let text = try parser.append(byte) { try await output(text) }
                        if parser.done { break }
                    }
                    try parser.finish()
                }
            stopStream = stop
            return stream
        } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }

    func cancel() { stopStream?(); stopStream = nil }
}
