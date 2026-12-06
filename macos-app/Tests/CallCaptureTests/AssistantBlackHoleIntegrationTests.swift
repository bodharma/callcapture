import AVFoundation
import CoreAudio
import Darwin
import Foundation
import Testing
@testable import CallCapture

private final class BlackHoleReadback: @unchecked Sendable {
    let device: AudioObjectID
    let rate: Double
    let channels: Int
    let queue = AssistantPCMQueue(limit: 2)
    private var proc: AudioDeviceIOProcID?

    init(device: AudioObjectID) throws {
        self.device = device
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format) == noErr,
              format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
              format.mSampleRate.isFinite, (8_000...192_000).contains(format.mSampleRate),
              format.mChannelsPerFrame == 2 else {
            throw AssistantError.invalid("BlackHole QA requires native interleaved Float32 stereo input.")
        }
        rate = format.mSampleRate
        channels = Int(format.mChannelsPerFrame)
    }

    func start() throws {
        var next: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, { _, _, input, inputTime, output, _, context in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            guard let context else { return noErr }
            let reader = Unmanaged<BlackHoleReadback>.fromOpaque(context).takeUnretainedValue()
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard buffers.count == 1, let buffer = buffers.first,
                  Int(buffer.mNumberChannels) == reader.channels, let data = buffer.mData else { return noErr }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            guard count > 0, count % reader.channels == 0, count <= Int(reader.rate) * reader.channels else { return noErr }
            let samples = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
            let host = inputTime.pointee.mHostTime
            _ = reader.queue.offer(.init(samples: samples, sampleRate: reader.rate, channels: reader.channels,
                source: .remote, timestamp: host == 0 ? ProcessInfo.processInfo.systemUptime : AVAudioTime.seconds(forHostTime: host)))
            return noErr
        }, Unmanaged.passUnretained(self).toOpaque(), &next)
        guard status == noErr, let next else { throw AssistantError.invalid("Cannot register BlackHole input IOProc (\(status)).") }
        proc = next
        let started = AudioDeviceStart(device, next)
        if started != noErr { stop(); throw AssistantError.invalid("Cannot start BlackHole input (\(started)).") }
    }

    func stop() {
        guard let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        self.proc = nil
    }

    deinit { stop() }
}

/// Explicit hardware QA only. Never selects or changes any system default device.
@MainActor @Suite("Opt-in BlackHole output integration") struct AssistantBlackHoleIntegrationTests {
    nonisolated private static let enabled = ProcessInfo.processInfo.environment["CALLCAPTURE_BLACKHOLE_QA"] == "1"
    nonisolated private static let meetingEnabled = ProcessInfo.processInfo.environment["CALLCAPTURE_MEETING_OUTPUT_QA"] == "1"

    private func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: result))
        try #require(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr)
        return result
    }

    private func defaults() throws -> [UInt32] {
        try [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
             kAudioHardwarePropertyDefaultSystemOutputDevice].map { try number(AudioObjectID(kAudioObjectSystemObject), $0) }
    }

    private func collect(_ reader: BlackHoleReadback, seconds: Double) async throws -> [AssistantAudioFrame] {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var frames: [AssistantAudioFrame] = []
        while ProcessInfo.processInfo.systemUptime < deadline {
            while let frame = reader.queue.take() { frames.append(frame) }
            try await Task.sleep(for: .milliseconds(5))
        }
        while let frame = reader.queue.take() { frames.append(frame) }
        try #require(!reader.queue.overflowed)
        try #require(frames.allSatisfy { $0.sampleRate == reader.rate && $0.channels == 2 && $0.samples.allSatisfy(\.isFinite) })
        return frames
    }

    private func rms(_ values: [Float]) -> Double {
        values.isEmpty ? 0 : sqrt(values.reduce(0) { $0 + Double($1) * Double($1) } / Double(values.count))
    }

    private func tone(seconds: Double, amplitude: Float) -> AssistantAudioFrame {
        let samples = (0..<Int(seconds * 24_000)).map { amplitude * Float(sin(2 * Double.pi * 1000 * Double($0) / 24_000)) }
        return .init(samples: samples, sampleRate: 24_000, channels: 1, source: .synthetic,
            timestamp: ProcessInfo.processInfo.systemUptime)
    }

    private func speechSamples(_ environment: [String: String]) throws -> [Float] {
        let path = try #require(environment["CALLCAPTURE_QA_WAV"])
        let source = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
        try #require(source.processingFormat.sampleRate == 24_000 && source.processingFormat.channelCount == 1)
        try #require(source.length > 0 && source.length <= 24_000 * 10)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)))
        try source.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try #require(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
    }

    /// Only with an explicitly authorized, already-open test meeting consuming BlackHole.
    @Test(.enabled(if: Self.meetingEnabled))
    func explicitMeetingOutputPlaysAuthorizedFileAndStops() async throws {
        let environment = ProcessInfo.processInfo.environment
        let uid = try #require(environment["CALLCAPTURE_QA_OUTPUT_UID"])
        try #require(AudioDeviceEnumerator.outputDevices().contains { $0.uid == uid && $0.name.hasPrefix("BlackHole") })
        let samples = try speechSamples(environment)
        let before = try defaults()
        let output = NativeConversationOutput()
        defer { output.stop(); #expect((try? defaults()) == before) }
        try await output.start(deviceUID: uid)
        let generation = UUID()
        output.flush(generation: generation)
        let began = ProcessInfo.processInfo.systemUptime
        for offset in stride(from: 0, to: samples.count, by: 960) {
            while output.speechQueuedSeconds > 0.8 {
                try Task.checkCancellation()
                try #require(output.deviceIsAvailable && ProcessInfo.processInfo.systemUptime - began < 15)
                try await Task.sleep(for: .milliseconds(10))
            }
            try output.enqueue(.init(samples: Array(samples[offset..<min(samples.count, offset + 960)]),
                sampleRate: 24_000, channels: 1, source: .synthetic, timestamp: ProcessInfo.processInfo.systemUptime),
                generation: generation, gain: 1)
        }
        try await output.drain(generation: generation)
        #expect(output.speechQueuedSeconds == 0)
        output.stop()
        #expect(!output.deviceIsAvailable && !output.capabilities.ready)
        #expect(try defaults() == before)
        print("Explicit meeting output: source_seconds=\(Double(samples.count) / 24_000), playback_seconds=\(ProcessInfo.processInfo.systemUptime - began), defaults_unchanged=true, stopped=true; receiving application must be verified separately")
    }

    private func save(_ frames: [AssistantAudioFrame], to url: URL, rate: Double) throws {
        try #require(url.pathExtension.lowercased() == "wav")
        let staging = url.deletingLastPathComponent().appendingPathComponent("blackhole-qa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("capture.wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false]
        var writer: AVAudioFile? = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { writer = nil }
        for frame in frames {
            let file = try #require(writer)
            let count = frame.samples.count / 2
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let data = try #require(buffer.floatChannelData)
            for index in 0..<count {
                data[0][index] = frame.samples[index * 2]
                data[1][index] = frame.samples[index * 2 + 1]
            }
            try file.write(from: buffer)
        }
        writer = nil
        try FileManager.default.linkItem(at: temporary, to: url)
    }

    @Test(.enabled(if: Self.enabled))
    func selectedDeviceReceivesPCMFlushesAndStopsWithoutChangingDefaults() async throws {
        let environment = ProcessInfo.processInfo.environment
        let uid = try #require(environment["CALLCAPTURE_QA_OUTPUT_UID"])
        let device = try #require(AudioDeviceEnumerator.outputDevices().first { $0.uid == uid && $0.name.hasPrefix("BlackHole") })
        try #require(AudioDeviceEnumerator.inputDevices().contains { $0.uid == uid })
        try #require(try number(device.id, kAudioDevicePropertyDeviceIsRunningSomewhere) == 0,
            "BlackHole is already in use; this isolated test must not interrupt another client.")
        let before = try defaults()
        let output = NativeConversationOutput()
        let reader = try BlackHoleReadback(device: device.id)
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { event in
            if let engine = event.object as? AVAudioEngine { print("BlackHole startup configuration event: running=\(engine.isRunning)") }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            output.stop()
            reader.stop()
            #expect((try? defaults()) == before)
        }
        try reader.start()
        try await output.start(deviceUID: uid)
        print("BlackHole startup: after_start_ready=\(output.capabilities.ready)")
        var generation = UUID()
        output.flush(generation: generation)
        print("BlackHole startup: after_flush_ready=\(output.capabilities.ready)")
        _ = try await collect(reader, seconds: 0.1)
        print("BlackHole startup: after_settle_ready=\(output.capabilities.ready)")
        try output.enqueue(tone(seconds: 0.4, amplitude: 0.2), generation: generation, gain: 0.5)
        let calibration = try await collect(reader, seconds: 0.6)
        try await output.drain(generation: generation)
        let active = calibration.filter { rms($0.samples) > 0.001 }
        try #require(!active.isEmpty, "No synthetic signal reached the selected BlackHole input.")
        var calibrationPeaks: [Float] = []
        for channel in 0..<2 {
            let values = active.flatMap { frame in stride(from: channel, to: frame.samples.count, by: 2).map { frame.samples[$0] } }
            let peak = values.map(abs).max() ?? 0
            try #require(peak > 0.00001 && peak < 1)
            calibrationPeaks.append(peak)
            let crossings = zip(values, values.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
            let frequency = Double(crossings) / (Double(values.count) / reader.rate)
            #expect((850...1150).contains(frequency))
        }
        #expect(output.speechQueuedSeconds == 0)
        // Compare gains without assuming the user's hardware volume is at unity.
        try output.enqueue(tone(seconds: 0.4, amplitude: 0.2), generation: generation, gain: 1)
        let fullGain = try await collect(reader, seconds: 0.6)
        try await output.drain(generation: generation)
        var gainRatios: [Float] = []
        for channel in 0..<2 {
            let peak = fullGain.flatMap { frame in stride(from: channel, to: frame.samples.count, by: 2).map { abs(frame.samples[$0]) } }.max() ?? 0
            let ratio = peak / calibrationPeaks[channel]
            #expect((1.8...2.2).contains(ratio))
            gainRatios.append(ratio)
        }
        try output.enqueue(tone(seconds: 1.5, amplitude: 3), generation: generation, gain: 1)
        let loud = try await collect(reader, seconds: 0.15)
        try #require(loud.contains { rms($0.samples) > 0.01 })
        let loudPeak = loud.flatMap(\.samples).map(abs).max() ?? 0
        #expect(loudPeak < 1)
        let stale = generation
        generation = UUID()
        let flushed = ProcessInfo.processInfo.systemUptime
        output.flush(generation: generation)
        #expect(output.speechQueuedSeconds == 0 && output.level == 0)
        #expect(throws: CancellationError.self) { try output.enqueue(tone(seconds: 0.1, amplitude: 0.2), generation: stale, gain: 1) }
        let tail = try await collect(reader, seconds: 0.35)
        try #require(tail.count >= 5)
        let silent = try #require(tail.first { $0.timestamp >= flushed && rms($0.samples) < 0.0001 })
        let flushDelay = max(0, silent.timestamp - flushed)
        #expect(flushDelay < 0.25)
        #expect(tail.suffix(5).allSatisfy { rms($0.samples) < 0.0001 })
        #expect(output.speechQueuedSeconds == 0)

        let samples = try speechSamples(environment)
        var captured: [AssistantAudioFrame] = []
        let playbackDeadline = ProcessInfo.processInfo.systemUptime + 15
        for offset in stride(from: 0, to: samples.count, by: 960) {
            while output.speechQueuedSeconds > 0.8 {
                try #require(output.deviceIsAvailable && ProcessInfo.processInfo.systemUptime < playbackDeadline)
                captured += try await collect(reader, seconds: 0.02)
            }
            let block = Array(samples[offset..<min(samples.count, offset + 960)])
            try output.enqueue(.init(samples: block, sampleRate: 24_000, channels: 1, source: .synthetic,
                timestamp: ProcessInfo.processInfo.systemUptime), generation: generation, gain: 1)
            captured += try await collect(reader, seconds: 0.005)
        }
        while output.speechQueuedSeconds > 0 {
            try #require(output.deviceIsAvailable && ProcessInfo.processInfo.systemUptime < playbackDeadline)
            captured += try await collect(reader, seconds: 0.02)
        }
        try await output.drain(generation: generation)
        captured += try await collect(reader, seconds: 0.15)
        try #require(!captured.isEmpty && captured.contains { rms($0.samples) > 0.005 })
        #expect((captured.flatMap(\.samples).map(abs).max() ?? 0) <= 0.5)
        let destination = URL(fileURLWithPath: try #require(environment["CALLCAPTURE_QA_LOOPBACK_WAV"]))
        try save(captured, to: destination, rate: reader.rate)
        output.stop()
        #expect(!output.deviceIsAvailable && !output.capabilities.ready && output.queuedSeconds == 0)
        let stopped = try await collect(reader, seconds: 0.2)
        try #require(stopped.count >= 5)
        #expect(stopped.suffix(5).allSatisfy { rms($0.samples) < 0.0001 })
        reader.stop()
        #expect(try defaults() == before)
        #expect(try number(device.id, kAudioDevicePropertyDeviceIsRunningSomewhere) == 0)
        print("BlackHole loopback: native_rate=\(reader.rate), channels=\(reader.channels), captured_seconds=\(captured.reduce(0) { $0 + $1.duration }), gain_ratios=\(gainRatios), flush_to_input_silence_seconds=\(flushDelay), oversignal_peak=\(loudPeak), defaults_unchanged=true, stopped=true")
    }
}
