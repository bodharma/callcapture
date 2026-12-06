import AVFoundation
import CoreAudio
import Foundation
import os

/// One capture producer; a slow assistant never waits on the real-time callback.
final class AssistantPCMQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [AssistantAudioFrame] = []
    private var duration: Double = 0
    private var overflow = false
    let limit: Double
    init(limit: Double = 2) { self.limit = limit }
    func offer(_ frame: AssistantAudioFrame) -> Bool {
        guard frame.duration.isFinite, frame.duration > 0, frame.timestamp.isFinite, lock.try() else { return false }
        defer { lock.unlock() }
        guard frames.count < 256, duration + frame.duration <= limit else { overflow = true; return false }
        frames.append(frame)
        duration += frame.duration
        return true
    }
    func take() -> AssistantAudioFrame? {
        lock.withLock {
            guard !frames.isEmpty else { return nil }
            let frame = frames.removeFirst()
            duration -= frame.duration
            return frame
        }
    }
    var overflowed: Bool { lock.withLock { overflow } }
}

/// Retains the converter's filter history between consecutive provider-boundary frames.
final class AssistantPCMConverter {
    private var converter: AVAudioConverter?
    private var rate: Double = 0
    private var targetRate: Double = 0
    func convert(_ frame: AssistantAudioFrame, to target: Double) throws -> [Float] {
        let samples = try frame.mono(at: frame.sampleRate)
        if frame.sampleRate == target { return samples }
        guard target.isFinite, (8_000...192_000).contains(target) else { throw AssistantError.invalid("Unsupported provider sample rate.") }
        if rate != frame.sampleRate || targetRate != target {
            guard let from = AVAudioFormat(standardFormatWithSampleRate: frame.sampleRate, channels: 1),
                  let to = AVAudioFormat(standardFormatWithSampleRate: target, channels: 1),
                  let next = AVAudioConverter(from: from, to: to) else { throw AssistantError.invalid("Audio conversion unavailable.") }
            next.primeMethod = .none
            converter = next; rate = frame.sampleRate; targetRate = target
        }
        guard let converter,
              let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(ceil(Double(samples.count) * target / rate) + 64))
        else { throw AssistantError.invalid("Audio conversion allocation failed.") }
        var offset = 0
        var error: NSError?
        converter.convert(to: output, error: &error) { requested, status in
            let count = min(Int(requested), samples.count - offset)
            guard count > 0 else { status.pointee = .noDataNow; return nil }
            input.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress! + offset, count: count) }
            offset += count
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard offset == samples.count else { throw AssistantError.invalid("The audio converter did not consume the full input frame.") }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

@MainActor protocol AssistantCaptureDevice: AnyObject {
    var isRecording: Bool { get }
    var nativeBuffer: AssistantPCMQueue? { get set }
    func startCapture(outputPath: URL?, outputDeviceUID: String?, micDeviceUID: String?, excludeOwnProcess: Bool, remoteProcessID: Int32?) async throws
    func emergencyStop()
    func discardFailedCapture()
}

@available(macOS 14.2, *)
extension AudioCaptureManager: AssistantCaptureDevice {}

@available(macOS 14.2, *)
@MainActor final class NativeConversationCapture: AudioCaptureProvider {
    private var capture: (any AssistantCaptureDevice)?
    private let makeDevice: @MainActor () -> any AssistantCaptureDevice
    init(makeDevice: @escaping @MainActor () -> any AssistantCaptureDevice = { AudioCaptureManager() }) { self.makeDevice = makeDevice }
    private(set) var queue = AssistantPCMQueue()
    var overflowed: Bool { queue.overflowed }
    var capabilities: ProviderCapabilities { .init(id: "coreaudio-process-tap", streaming: true, ready: capture?.isRecording == true) }
    func start(outputUID: String, microphoneUID: String?, processID: Int32?) async throws {
        emergencyStop()
        let owned = makeDevice()
        capture = owned
        queue = AssistantPCMQueue()
        owned.nativeBuffer = queue
        do {
            try await owned.startCapture(outputPath: nil, outputDeviceUID: outputUID,
                micDeviceUID: microphoneUID, excludeOwnProcess: true, remoteProcessID: processID)
            guard capture === owned, !Task.isCancelled else { throw CancellationError() }
        } catch {
            owned.discardFailedCapture()
            owned.nativeBuffer = nil
            if capture === owned { capture = nil }
            throw error
        }
    }
    func take() -> AssistantAudioFrame? { queue.take() }
    func stop() async { emergencyStop() }
    func emergencyStop() { capture?.emergencyStop(); capture?.nativeBuffer = nil; capture = nil }
}

struct PlaybackFrameBudget {
    private(set) var pending = 0
    var seconds: Double { Double(pending) / 24_000 }
    mutating func schedule(_ count: Int) throws {
        guard (0...48_000).contains(count), pending <= 48_000 - count else {
            throw AssistantError.invalid("Playback queue overflow. Reduce model latency or stop microphone mixing.")
        }
        pending += count
    }
    mutating func completed(_ count: Int) { pending -= count }
}

/// Per-device playback only; never writes a system default audio property.
@MainActor final class NativeConversationOutput: AudioOutputProvider {
    private var engine: AVAudioEngine?
    private let speech = AVAudioPlayerNode()
    private let microphone = AVAudioPlayerNode()
    private var speechBudget = PlaybackFrameBudget()
    private var microphoneBudget = PlaybackFrameBudget()
    private var generation = UUID()
    private var run = UUID()
    private var deviceUID = ""
    private var starting = false
    private let speechConverter = AssistantPCMConverter()
    private let micConverter = AssistantPCMConverter()
    private(set) var level: Float = 0
    var capabilities: ProviderCapabilities { .init(id: "coreaudio-device-output", sampleRates: [24_000], streaming: true, ready: !starting && engine?.isRunning == true) }
    var queuedSeconds: Double { max(speechBudget.seconds, microphoneBudget.seconds) }

    var speechQueuedSeconds: Double { speechBudget.seconds }

    func start(deviceUID: String) async throws {
        stop()
        guard let device = AudioDeviceEnumerator.outputDevices().first(where: { $0.uid == deviceUID }) else {
            throw AssistantError.invalid("Output device unavailable. Connect BlackHole and select its output.")
        }
        let engine = AVAudioEngine()
        let revision = run
        self.engine = engine; self.deviceUID = deviceUID
        starting = true
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            changes.withLock { $0 &+= 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        do {
            guard let unit = engine.outputNode.audioUnit else { throw AssistantError.invalid("Audio output unit unavailable.") }
            var id = device.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout.size(ofValue: id)))
            guard status == noErr else { throw AssistantError.invalid("Cannot open the selected output device (\(status)).") }
            let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
            engine.attach(speech); engine.attach(microphone)
            engine.connect(speech, to: engine.mainMixerNode, format: format)
            engine.connect(microphone, to: engine.mainMixerNode, format: format)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            repeat {
                try Task.checkCancellation()
                guard self.engine === engine, run == revision else { throw CancellationError() }
                guard AudioDeviceEnumerator.outputDevices().contains(where: { $0.uid == deviceUID && $0.id == device.id }),
                      engine.outputNode.auAudioUnit.deviceID == device.id else {
                    throw AssistantError.invalid("Selected audio device changed during startup. Reconnect it and start again.")
                }
                if !engine.isRunning { engine.prepare(); try engine.start() }
                let before = changes.withLock { $0 }
                // Binding a different hardware rate can stop the engine on a later configuration callback.
                try await Task.sleep(for: .milliseconds(150))
                try Task.checkCancellation()
                guard self.engine === engine, run == revision else { throw CancellationError() }
                guard AudioDeviceEnumerator.outputDevices().contains(where: { $0.uid == deviceUID && $0.id == device.id }),
                      engine.outputNode.auAudioUnit.deviceID == device.id else {
                    throw AssistantError.invalid("Selected audio device changed during startup. Reconnect it and start again.")
                }
                if ProcessInfo.processInfo.systemUptime < deadline, engine.isRunning, changes.withLock({ $0 }) == before {
                    starting = false
                    speech.play(); microphone.play()
                    return
                }
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw AssistantError.invalid("The selected audio device did not stabilize. Check its connection and start again.")
        } catch {
            if self.engine === engine, run == revision { stop() }
            else { engine.stop() }
            throw error
        }
    }

    func enqueue(_ frame: AssistantAudioFrame, generation: UUID, gain: Float) throws {
        guard self.generation == generation else { throw CancellationError() }
        guard deviceIsAvailable, gain.isFinite, (0...1).contains(gain) else { throw AssistantError.invalid("Audio output stopped; select an available device and restart.") }
        let isMic = frame.source == .microphone
        let samples = try (isMic ? micConverter : speechConverter).convert(frame, to: 24_000)
        guard !samples.isEmpty else { return }
        let count = samples.count
        let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { throw AssistantError.invalid("Playback memory allocation failed.") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let output = samples.map { max(-0.49, min(0.49, $0 * gain * 0.49)) }
        output.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: output.count) }
        level = output.map(abs).max() ?? 0
        let currentRun = run
        if isMic { try microphoneBudget.schedule(count) } else { try speechBudget.schedule(count) }
        (isMic ? microphone : speech).scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.run == currentRun else { return }
                if isMic { self.microphoneBudget.completed(count) }
                else if self.generation == generation { self.speechBudget.completed(count); if self.speechBudget.pending == 0 { self.level = 0 } }
            }
        }
    }

    func drain(generation: UUID) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while speechBudget.pending > 0 {
            try Task.checkCancellation()
            guard self.generation == generation else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline, deviceIsAvailable else { throw AssistantError.invalid("Playback stopped or the selected device disconnected.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    var deviceIsAvailable: Bool {
        guard !starting, let engine, engine.isRunning,
              let device = AudioDeviceEnumerator.outputDevices().first(where: { $0.uid == deviceUID }) else { return false }
        return engine.outputNode.auAudioUnit.deviceID == device.id
    }
    func flush(generation: UUID) {
        self.generation = generation
        speech.stop(); speechBudget = .init(); level = 0
        if !starting, engine?.isRunning == true { speech.play() }
    }
    func stop() {
        run = UUID(); generation = UUID()
        starting = false
        speech.stop(); microphone.stop(); engine?.stop()
        if let engine {
            if engine.attachedNodes.contains(speech) { engine.detach(speech) }
            if engine.attachedNodes.contains(microphone) { engine.detach(microphone) }
        }
        engine = nil; speechBudget = .init(); microphoneBudget = .init(); level = 0
    }
}
