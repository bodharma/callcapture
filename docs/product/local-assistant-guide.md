# Local AI Assistant — development validation

The assistant extends the existing local UI and has its own Start, Stop and emergency stop. Starting a recording never starts the assistant. This implementation is under development: passing fixture tests is separate from an installed model, working virtual-microphone routing or meeting-platform compatibility.

The authorized local setup now runs version 0.3.0 from `/Applications/CallCapture.app`. Reopening the application from Finder with no visible window opens the full Live workspace. Expand **AI Assistant** there; opening the window starts neither recording nor the assistant. The compact live panel remains available from the menu. Ukrainian Assisted mode was initially configured; the user subsequently selected Sandbox for an authorized test. The tested local 4B model, authorized personal voice, BlackHole output and VAD are installed. Configuration survives closing/reopening the window. Provider selections are session configuration, not durable preferences across an application restart.

## Setup

1. Start a local VoiceStudio backend and an OpenAI-compatible instruction-model server. Default service roots are `http://127.0.0.1:3900` and `http://127.0.0.1:11434/v1`. Keep both bound to loopback. The application refuses public/LAN URLs and redirects. It neither starts services nor downloads speech/LLM models automatically.
2. Install BlackHole separately. In the meeting application's own controls, choose BlackHole as its microphone and choose headphones/another physical device for incoming participant audio. The assistant does not change macOS defaults or meeting settings. Select those same devices by UID in its panel. A microphone UID must refer to a physical input, not the synthetic loopback path.
3. Open **AI Assistant** from the menu bar or expand the panel at `/live`. Enter the local URLs and optional bearer tokens, then **Discover providers**. Select the installed speech model, stable voice-profile ID and instruction model. Tokens go to Keychain and never come back in the HTTP response. Blank token inputs preserve existing credentials.
4. For streaming recognition, explicitly use **Prepare VAD** once to install the existing FluidAudio/Silero model. Ordinary Start only loads an existing VAD model; it must not download one silently. VoiceStudio's current WebSocket chooses the active ASR model/language server-side; selecting English/Ukrainian/Auto in this panel controls the conversation prompt, not a server-side model switch.
5. Confirm authorization for the selected voice before any speech mode. Sandbox additionally requires a fresh acknowledgment that participants know this is an AI-assisted test. Test Manual speech first, then Copilot, then Assisted, then Sandbox. Use only a conversation whose participants explicitly agreed to the test.

## Modes and controls

The locally validated instruction runtime is MLX LM at `http://127.0.0.1:8081/v1`, with the pinned 4-bit Josiefied Qwen3 4B model under this repository's ignored `models/llm/josiefied-qwen3-4b-instruct-4bit` directory. Enter that URL and discover providers; select the model entry whose path ends with that directory. The initial Ollama default remains configurable. See [validation results](local-assistant-validation.md) for the tested scope and runtime receipts.

For OmniVoice, Call Capture requests the documented eight-step fast preset per utterance without changing VoiceStudio's global performance selection. Other engines keep their own generation settings. The selected session language reaches TTS; Automatic omits an explicit language. LLM replies request spoken clock times rather than digital `HH:MM` text. The tested 4B model can still produce awkward Ukrainian wording and synthesis can still take several seconds. Review suggestions in Assisted mode.

| Mode | Input and output |
| --- | --- |
| Recording | Leaves the recorder and its post-processing unchanged. No assistant generation or output. |
| Copilot | Generates an editable suggestion from committed transcripts. No audio output, including microphone forwarding. Existing chunked local transcripts are an alternative to VoiceStudio in this mode only. |
| Manual speech | Synthesizes explicitly entered text with the selected authorized profile. No LLM or recognition is required. |
| Assisted | Generates suggestions; speaking requires a separate approval of the exact edited reply. |
| Autonomous sandbox | After explicit Start, uses final transcripts and configurable endpoint timing for automatic replies. No automatic opening announcement. |

Microphone routing is explicit: **Off** never forwards the microphone through the application; **Mix** forwards it alongside synthetic speech; **Takeover only** forwards it after Take over. The last option allows exclusive synthetic speech until the human takes over. To use a physical microphone directly instead, select it in the meeting application's controls. The app does not silently restore a system-wide route it never changed.

**Mute AI** cancels synthetic output. **Take over** stops generated speech and automatic answering; **Resume** is explicit. **Emergency stop** in both the panel and native menu cancels pending work, flushes playback and stops the assistant's capture. It does not stop or delete the independent recording. Switching between compact/full views must not allow an old Start response to override emergency stop.

Output initialization waits for the explicitly selected device to stabilize, for up to two seconds. A failed or disconnected route requires a new explicit Start. Existing device volume is preserved: the local BlackHole test found a −24 dB master setting, below the tested local recognizer's detection threshold for the captured file. Google Meet nevertheless received and captioned the same voice correctly at that unchanged setting. Check audibility with the intended participant before changing any level; the assistant does not raise system or device volume automatically.

The saved recording remains mixed audio plus its existing stems. Assistant recognition uses separate native-rate remote/microphone frames before the recording conversion; its own process is excluded from the assistant tap. Use headphones: process exclusion prevents digital self-capture, but it cannot remove acoustic playback leaking into a physical microphone or a remote participant echoing the output.

## Data and retention

Session context contains the objective, persona, approved facts/notes and this assistant session's participant/synthetic turns. It never loads older recordings, shell tools, account secrets, payment tools or external memory. The prompt and transcript have fixed budgets; old evidence can fall outside the rolling window. This version retains source turns within that window rather than inventing an automatic summary. Cross-session memory and semantic summary generation are not enabled.

Assistant transcripts stay in memory unless **Retain assistant transcript** is selected. Opt-in JSON output goes to `~/Library/Application Support/CallCapture/AssistantSessions/`. Generated PCM is not written to a new recording. The existing recorder's files continue to use its existing session controls and explicit deletion; no automatic deletion of historical recordings is introduced. Automatic expiry for existing recordings is not implemented by the assistant retention toggle.

## Measurements and limits

The panel reports native capture delivery delay, Silero inference time, endpoint delay, STT partial/final timing, LLM first-token timing, TTS first-audio time/delivered-stream real-time factor, output scheduling delay, local interruption-to-flush time, queue depth and detected drops. The delivered-stream factor includes playback backpressure; it does not isolate model inference speed. Distributions are rolling windows of at most 256 samples: p50 requires 5, p95 20 and p99 100 samples. Missing percentiles are not zeros.

App CPU and RSS/peak RSS cover the application process and exclude a separate VoiceStudio/LLM process. Separate half-second counters report machine-wide CPU, Apple GPU utilization when IORegistry exposes it, and non-free physical RAM/peak including file caches. On a unified-memory Mac the RAM counter includes the whole machine, not an isolated model allocation. Unsupported GPU readings remain unavailable. Output scheduling and buffer flush are software observations; physical audibility, virtual-microphone delivery and barge-in-to-silence require an end-to-end measurement. Do not use these counters to claim measured real-time inference performance or model-specific GPU/memory consumption.

The endpoint detector uses Silero activity plus a configurable silence interval and a maximum utterance bound. Authoritative STT summaries commit text. A separate semantic end-of-turn model has not been integrated. Native VAD frames are 256 ms; actual detection and total conversational latency still need measurements on the selected models.

**Maximum reply tokens** defaults to 512. If the model reaches that budget, a warning preserves the received suggestion and Listening remains available. Sandbox speaks only completed sentences and omits an unfinished tail. Ask for a shorter reply or increase a lower configured budget; the next reply clears the warning. Transport failures, missing completion markers and tool-call responses still stop synthetic output safely.

Raw `audio/pcm` is verified as signed little-endian mono 24 kHz. A conflicting format, odd sample, empty body, incorrect declared length or failed stream stops output. For a chunked response without a content length, a clean premature EOF on a sample boundary cannot be distinguished from success by this API. Cancelling the client silences local output but cannot prove that a remote model kernel stopped computing.

## Model and dependency registry

[local-ai-models.json](local-ai-models.json) records exact upstream revisions, language declarations and license metadata. All runtime-performance entries remain unverified until measured with the selected backend adapter. An engine's HTTP streaming capability does not establish within-sentence native model streaming.

Qwen3-TTS Base models list ten languages, which do not include Ukrainian. Chatterbox Turbo is English-only. CosyVoice3 and VoxCPM2 also do not list Ukrainian in the checked cards. OmniVoice lists Ukrainian but distinguishes Apache-2.0 code from noncommercial pretrained weights, with additional tokenizer terms. These are upstream declarations; this project has not measured pronunciation or cloned-voice quality. See the linked model cards in the registry before choosing a deployment model.

No new package dependency is added. Existing native dependencies reused here are FluidAudio (Apache-2.0, including its Silero integration), Hummingbird (Apache-2.0) and GRDB (MIT); system AVFoundation/CoreAudio/CoreML remain OS frameworks. CallCapture and the external VoiceStudio application are AGPL-3.0. BlackHole is installed separately under its upstream GPL-3.0 terms. Pipecat (BSD-2-Clause) was evaluated and not installed because the existing native primitives cover this pipeline. Downloaded model weights and community quantizations retain their own licenses; selecting a local server is not license verification.

## Compatibility and outstanding acceptance

| Surface | Source/protocol tests | Authorized end-to-end call |
| --- | --- | --- |
| Zoom desktop | Generic CoreAudio/virtual-device adapter only | Not run |
| Meet in Chrome | Production output → BlackHole microphone received and correctly captioned in an authorized empty room | Second participant, remote-only capture and full conversation controls not run |
| Meet in Safari | Generic CoreAudio/virtual-device adapter only | Not run |
| FaceTime | Generic CoreAudio/virtual-device adapter only | Not run |
| Phone / iPhone Continuity | Generic CoreAudio/virtual-device adapter only | Not run |
| Microsoft Teams | Generic CoreAudio/virtual-device adapter only | Not run |
| Slack Huddles | Generic CoreAudio/virtual-device adapter only | Not run |

For each surface, verify remote-only recognition, physical mic routing, synthetic marks, actual selected voice, explicit approval, participant acknowledgment, interruption and device disconnection independently. Start with a synthetic authorized test partner; retain the platform/build, device UIDs, provider/model revisions and measured latency/memory receipt without bearer tokens or voice samples. A passing HTTP fixture is not call compatibility.

Phases 1–5 provide the reviewable implementation and synthetic checks. Live providers and local BlackHole transmission have separate passing receipts in [validation results](local-assistant-validation.md). Participant-side delivery, physical feedback tests and phase-6 conversation latency/GPU/unified-memory benchmarks remain prerequisites to a validated rollout. Phase 7 translation, persistent conversation memory, alternative runtime adapters and a native virtual driver remain future work.
