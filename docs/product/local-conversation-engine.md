# Local conversation engine

## Discovery — 2026-12-05

Audited base: `8535955bfd8c278151204c9059d7e556913d062d`.

| Area | Existing implementation | Consequence |
| --- | --- | --- |
| Application | Swift/SwiftUI shell, Hummingbird loopback API, React/TypeScript UI | Keep native ownership of permissions, audio and session state; extend the active-call UI. |
| Capture | `Sources/Capture/AudioCaptureManager.swift`: CoreAudio process tap and private aggregate; native device rate; separate mic/system downmixes | Reuse this implementation. Add a bounded native-rate side channel before the existing 16 kHz recording conversion. |
| Remote isolation | Global process tap, optionally restricted to an output device | Conversation capture must exclude this application's audio; allow selecting a specific remote process. No ScreenCaptureKit or other capture fallback exists in the audited code. |
| Recording | Mixed WAV plus mic/system stems, finalized independently of live processing | Keep recording defaults and post-processing intact. Conversation capture may run independently without writing temporary recordings. |
| Live recognition | `LivePCMBuffer` → `LivePCMWindowBuilder` → persistent `LiveWorkerProcess` → Python `LiveTranscriber` | Already live, but chunked Whisper inference: 3 s preview, 6 s final windows, 1 s overlap. Not token-streaming recognition and unsuitable as an unmeasured low-latency turn detector. |
| Events | Typed `LiveWorkerEvent`, committed `LiveTurn`, provisional partials; native observation → SSE → React | Reuse the UI/API/event patterns. Partial hypotheses must never initiate speech. The existing event hub's internal inbox is unbounded; do not route PCM through it. |
| Lifecycle | `AppModel.startRecording/stopRecording`, independent failure handling in `LiveMeetingController`, emergency shutdown | New assistant controller owns separate tasks and generation IDs. Recording start must not activate it. |
| Storage | GRDB SQLite sessions/jobs/settings; atomic JSON live-map sidecars; Keychain credential store | Reuse settings/Keychain. Assistant context stays in memory by default; optional session transcript persistence is separate from recording retention. |
| Devices | CoreAudio UIDs and hardware/default-device listeners | Reuse enumeration; assistant output must fail closed on disconnect instead of silently selecting speakers. |
| Permissions | Audio-input entitlement, microphone and system-audio usage descriptions; hardened-runtime worker exception | No meeting-provider API or new platform permission is needed. Hardware permission and routing checks still require an authorized local session. |
| Dependencies | GRDB, FluidAudio, Hummingbird; Python Whisper/numpy; React/Vite | FluidAudio already contains Silero VAD. Native async streams, URLSession HTTP/SSE/WebSocket and AVFoundation cover the runtime; no Pipecat dependency is needed. |

Baseline: 47 selected Swift tests, 45 Python live-recognition tests and 19 web live/event tests pass. These are synthetic/source tests, not a call-platform compatibility result.

## Design

The supplied 21-section specification is the feature contract. Implement phases 0–5 as one reviewable change, with instrumentation and an honest validation matrix for phase 6. Translation, persistent cross-session memory, alternative runtime adapters and a new virtual driver remain phase 7.

```text
Remote process ──┐
Physical mic ────┴─ existing CoreAudio capture, native-rate bounded queue
                              │
                provider-boundary resampling → Silero activity
                              │
                 VoiceStudio WebSocket → committed transcript
                              │
                 bounded context → local LLM SSE
                              │
             suggestion / approval / disclosed sandbox turn
                              │
                   sentence-wise VoiceStudio PCM stream
                              │
                bounded device playback → selected BlackHole UID

Recording controller ── existing capture, WAVs, live map and post-processing
                         independent of assistant failure and stop
```

All service URLs are restricted to literal loopback addresses or `localhost`; redirects are refused. Tokens are optional, write-only in the API and retained only in Keychain. The assistant never inherits the recording application's cloud-provider choice. Discovery verifies the VoiceStudio protocol/version, WebSocket transport and PCM input; `/v1/models` and `/v1/audio/voices` supply actual installed identifiers. Raw TTS additionally validates HTTP status/content type against the documented s16le/mono/24 kHz contract. Unknown protocols/formats disable output.

Copilot cannot enter an audio-output path. Assisted speech requires a separate explicit approval action for the edited reply. Autonomous sandbox requires an explicit session-start acknowledgment of participant awareness; at the user's request it has no automatic opening announcement. A voice must be explicitly authorized by the user; saved profiles are addressed by stable ID. Generated speech and microphone passthrough have independent playback queues; takeover cancels generation, flushes synthetic PCM and preserves user control of microphone routing. Never change the macOS default input/output or meeting-app selection.

Each interruption advances a generation token before cancelling work and flushing playback. Network completions, transcript finals and queued audio belonging to a previous generation cannot resume playback. Device removal, overflow, malformed provider responses and memory pressure stop synthetic output and surface actionable errors while recording continues. Native process exclusion removes digital self-feedback; acoustic echo through speakers still needs headphones or a validated echo-cancellation path.

Context contains only this session's objective, persona, approved facts/notes, committed participant turns and synthetic replies. Bound message length, message count and total characters/token budget. No tool schemas, shell execution, credentials or implicit historical-recording context are provided. Persisting session data is opt-in. Rolling summaries must be evidence-based; an unsupported summary must not silently replace source turns.

## Implementation plan

1. **Contracts and providers.** Define all ten requested provider interfaces with capabilities and typed events. Implement loopback-only VoiceStudio discovery, dynamic models/voices, incremental PCM TTS, WebSocket STT, OpenAI-compatible local LLM SSE and explicit cancellation. Test malformed discovery, authentication, endpoint escape/redirect, split PCM samples, incomplete streams, partial/final distinction, bounded output and cancellation.
2. **Audio.** Add optional native-rate capture consumption without changing recording-only defaults. Exclude the application process from assistant taps. Implement device-UID output, provider-boundary resampling, mono/stereo mapping, bounded mic/synthetic queues, gain/clipping control, flush and disconnect handling. Test conversion, queue overflow, stale generations and routing safety; hardware results remain separate.
3. **Orchestration.** Reuse FluidAudio's Silero VAD, separate endpoint timing from activity, stream recognition and sentence-wise replies. Add explicit mode/state transitions, approval, participant acknowledgment, mute, takeover, emergency stop, context bounds and latency distributions. Test no copilot transmission, no partial-triggered replies, stale-result rejection and failure isolation.
4. **API/UI.** Add authenticated assistant endpoints using existing security middleware and an AI Assistant panel in the current live interface. Include mode/source/device/voice/model selectors, instructions, transcript, editable suggestions, approval/speak controls, readiness, levels and measured metrics. Add React and API tests for approval and emergency controls. Keep secrets write-only.
5. **Validation/docs.** Run Swift, Python and web regression suites and production web build. Record provider/model licenses with unknown model claims explicitly unverified. Document reproducible hardware/call tests and measured synthetic benchmarks separately from live latency. Do not mark Zoom, Meet, Safari, FaceTime, Continuity, Teams or Huddles compatible without an authorized end-to-end run.

## Runtime verification boundary

At discovery time VoiceStudio is installed but its default service is not listening. The default Ollama port is also unavailable. A running llama.cpp server is an embedding service, not a verified instruction model, and must not be repurposed. No models, virtual drivers, system routes or public listeners were installed or changed during discovery.

## Sources

- [VoiceStudio speech API](https://github.com/debpalash/VoiceStudio/blob/main/docs/agentic-voice.md), [discovery and streaming protocol](https://github.com/debpalash/VoiceStudio/blob/main/docs/speech-platform.md), [discovery implementation](https://github.com/debpalash/VoiceStudio/blob/main/backend/api/routers/speech_platform.py).
- [Pipecat example](https://github.com/debpalash/VoiceStudio/blob/main/examples/agentic/pipecat_minimal.py): speech adapters only; transport and LLM remain application-owned.
- [BlackHole](https://github.com/ExistentialAudio/BlackHole), [Silero VAD](https://github.com/snakers4/silero-vad), [CoreAudio process taps](https://developer.apple.com/documentation/CoreAudio/capturing-system-audio-with-core-audio-taps).
