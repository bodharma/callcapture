# Local assistant validation — 2026-12-05

**Status: implementation, fixture regressions, live English/Ukrainian STT, local LLM generation/cancellation, authorized personal-voice synthesis, local BlackHole transmission and Google Meet microphone/caption reception pass; two-participant conversation acceptance is pending.**

Repository branch: `feat/local-conversation-engine`, based on `8535955bfd8c278151204c9059d7e556913d062d`. Changes are local and uncommitted. A later explicitly authorized local installation replaced the running 0.1.0 with 0.3.0 while preserving the original bundle and database backup. No external release, participant call or system-wide audio-routing change was performed.

Review build: `macos-app/.build/CallCapture-Conversation-20261205.app`. The existing assembly/signing scripts produced an ad-hoc signed bundle, now also installed at `/Applications/CallCapture.app` and launched with the user's authorization. Deep/strict signature verification, executable equality and the production web-entry comparison pass. The full native Live workspace and actual provider readiness were inspected; microphone/process-tap permissions and a live Assisted conversation remain separate checks.

## Verification receipts

| Check | Result | Scope |
| --- | --- | --- |
| `cd macos-app && swift test --skip-build` after the meeting QA adapter | **454 pass, 7 opt-in live/hardware cases skipped**; 461 registered tests, 84 suites, Swift Testing body 3.347 s; two XCTest checks also pass | Full native regression: existing recording, transcription integration, database, security, events, assistant controls/providers, resource sampler, bounded output/TTS startup, selected language and engine-scoped synthesis settings. |
| `cd python-worker && .venv/bin/python -m pytest --no-cov -q` | **292/292 pass**, 2.68 s | Existing worker pipeline, unchanged by this feature. |
| `cd web && npm test` | **171/171 pass**, 18 files, 2.27 s | Existing UI plus explicit activation, approval, consent, emergency-stop remount and pending-draft regressions. |
| `cd web && npm run build` | **Pass** | TypeScript checking and production Vite assets after resource-readout integration. |
| `git diff --check` and model-registry JSON parse | **Pass** | Whitespace and registry syntax. |

The earlier 449-test native command was measured with `/usr/bin/time -l`: 24.91 s total command wall time, maximum resident set size 151,699,456 bytes (144.67 MiB). This includes Swift test-launch/package infrastructure and the then-current native fixtures. It is **not** the conversational app's inference latency, GPU consumption or model memory. No swaps were reported by that command. The final 461-case run was not remeasured with that command. Build-plus-test memory is not a comparable model benchmark.

Focused checks include exact native-rate PCM conversion totals, integer playback completion with a nonuniform tail, backpressure for burst speech/tokens, approved versus unapproved speech, partial versus final transcripts, silent sandbox startup, cancelled setup/handshake/probe requests, delayed audio after takeover, ordered overlapping finals, recording-session isolation and a connected-but-stalled playback deadline. See [native lifecycle evidence](native-fixes-report.md), [provider contract evidence](local-provider-report.md) and [UI evidence](assistant-ui-report.md).

## Independent review

Provider review found eager-stream overflow during paced playback; the final implementation backpressures both TTS and token production. Native review found setup/disclosure, microphone routing, stale provider/turn/session ownership and floating-point drain defects; targeted regressions now cover their fixes. Final review also required a cancellation check before any queued model request and positive sandbox disclosure gain. All reported findings were closed by source re-review.

TypeScript review closed two races: an old Start response after a compact/full remount cannot override emergency stop, and an in-flight Speak response cannot delete a newer draft. The optional system-resource readings and their missing-value behavior were reviewed separately.

## Runtime inspection

Initial inspection found VoiceStudio stopped. With the user's subsequent authorization, the existing VoiceStudio 0.5.8 runtime was started headlessly on `127.0.0.1:3900`. Health and live discovery pass. Model-download and telemetry environment flags are disabled; no GUI, public listener or new dependency was required. The default Ollama endpoint is not running. An existing embedding-model service and installed Call Capture process were left unchanged.

### Authorized local-service QA

| Check | Observed result | Limit |
| --- | --- | --- |
| Production Swift VoiceStudio discovery | Protocol v1.0, service 0.5.8, three speech engine IDs and two stable voice-profile IDs | One personal profile explicitly authorized by the user and synthesized; the other remains unused |
| Live transcription WebSocket, cached Parakeet | English and Ukrainian synthetic files both pass through the production Swift adapter; partial hypotheses and committed summaries arrive | The earlier local acknowledgement gate was resolved through VoiceStudio's official API; backend code and gates were not modified |
| English batch transcription, cached MIT faster-whisper | HTTP 200; 3.40 s synthetic file transcribed correctly in 9.445 s request wall time | First request after backend startup; includes model loading and is not streaming latency |
| Ukrainian batch transcription, same model | HTTP 200; 4.80 s synthetic file transcribed correctly in 7.422 s request wall time | Subsequent warm request, different input; not a language performance comparison |
| Backend memory after both requests | Approximately 2.81 GiB process RSS at one idle observation | Not peak memory, total unified memory or a model benchmark |

The files were generated silently using already-installed system voices and sent only to loopback. No microphone, personal voice sample, recording or call audio was used. A single observation per language cannot support p50/p95/p99 or real-time claims.

Licence clarification: [NVIDIA explicitly permits personal and commercial use of original Parakeet v3 under CC BY 4.0](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3). VoiceStudio's refusal comes from its local `NOASSERTION` classification of the ONNX conversion and acknowledgement policy. It is not a finding that personal use is prohibited or that a paid licence is needed. The user confirmed that this project is for personal use.

After that clarification, the local acknowledgement for this one cached model was recorded using `POST /models/licenses/accept` with the current terms fingerprint. No installer, new model download, paid service, backend-source patch or voice-ownership attestation was involved. The earlier `model_licence_required` result is historical, not a current blocker.

| Streaming sample | Partial events | First partial from session start | Final after all input sent | Result |
| --- | --- | --- | --- | --- |
| English, 3.400125 s | 1 | 1.757 s | 0.489 s | Expected sentence and keywords; discovery plus STT tests pass |
| Ukrainian, 4.8045 s | 6 | 0.890 s | 0.186 s | Expected sentence and keywords; STT test passes |

Both runs paced 512-sample blocks at 16 kHz. English was the first Parakeet session and Ukrainian followed it; these single samples do not establish percentiles or comparative language performance. The input was a file, so these numbers exclude physical capture, turn detection, LLM generation, speech synthesis and playback.

The live rejection exposed a client bug: `send()` could replace the backend error with “Start transcription before sending PCM.” The provider now retains session-specific errors, maps the licence rejection to an actionable static message without echoing backend text, and briefly joins the current reader before choosing a transport-error fallback. Cancellation and a replacement session retain priority. Parser and local WebSocket regressions cover rejection during send/finalization and recognizer reuse. Opt-in `AssistantLiveIntegrationTests` exercise the actual service; regular test runs never contact it.

The six-session WebSocket rejection regression passes in 0.018 s. Independent source re-review closed the protocol-error/transport-close race with no remaining findings. The reader gets a 250 ms grace window before cancellation; a frame already discarded by Foundation cannot be reconstructed. The refreshed review bundle passes deep/strict signature verification, retains the current executable UUID and matches the production web entry. It remains unlaunched.

No cached 4B–8B instruction model was initially found. After explicit download approval, `mlx-community/Josiefied-Qwen3-4B-Instruct-2507-abliterated-v1-4bit`, revision `745df8d0931287ee485719ebb102bc6ab834f017`, was downloaded with one file worker into the repository's ignored `models/llm/josiefied-qwen3-4b-instruct-4bit` directory. Twelve files, 2,278,971,801 bytes, completed in 31.639 s; all expected file sizes and 4-bit Qwen3 configuration were checked. Existing cached 27B/35B models were not loaded. The user later confirmed one selected personal voice for local test synthesis.

### Local language-model QA

The existing MLX LM 0.31.3 runtime serves only `127.0.0.1:8081`, API root `http://127.0.0.1:8081/v1`. The chosen directory appears in actual model discovery. Runtime flags disable thinking, use one prompt/decode slot, bound the retained prompt cache to 256 MiB and default to short responses. Hugging Face/Transformers offline flags are enabled; remote-code trust and external tools are not enabled. This reuses installed MLX 0.32.1, Transformers 5.15.1 and Hugging Face Hub 1.28.0; no package installation was needed.

The production Swift LLM adapter was tested with a 4096 context budget and 96 response tokens. The synthetic prompt requires one short reply preserving the approved meeting time literally as `09:00`. Assertions require exactly that complete timestamp, rather than accepting an isolated digit in a wrong time.

| Sample | First text event | Completed response | Observed reply |
| --- | --- | --- | --- |
| English, first generation after server start | 1.819 s | 1.983 s | Yes, I can attend tomorrow at 09:00. |
| Ukrainian, subsequent request | 0.257 s | 0.546 s | Так, мені підходить зустріч завтра о 09:00. |

The test cancels a longer generation after its first text event. The client stream reports cancellation in 0.000089 s with no queued events, then a new greeting request completes. This measures client cancellation, not a server/GPU stop latency or barge-in-to-silence. SSE text-event counts are not asserted to be tokenizer token counts. All generation, cancellation and recovery checks pass in one 3.370 s live test; independent source review closed the timestamp-assertion finding.

Apple `vmmap -summary` reports this MLX server's physical footprint as `2.5G`, lifetime peak `2.8G`, after the test. A separate 25-second RSS sample peaks at 392,249,344 bytes; RSS excludes much of Metal's allocation and must not be presented as total model memory. Physical footprint is process-scoped, not whole-machine RAM, and excludes the separate speech backend. Single English/Ukrainian observations do not establish percentiles, broad language quality or full conversation latency.

Installed package metadata declares MIT for MLX/MLX LM and Apache-2.0 for Transformers/Hugging Face Hub. The original Qwen base card declares Apache-2.0; the derivative and conversion cards omit a licence label. The [model registry](local-ai-models.json) records that distinction and pinned sources without introducing a runtime gate for missing metadata. No commercial distribution clearance is claimed.

### Authorized personal-voice QA

The user explicitly confirmed the selected saved personal voice for a local synthetic test. Stable profile IDs are resolved by discovery and passed through local environment variables; the ID and name are not embedded in fixtures or this report. No reference sample, audio or transcript was uploaded. No playback device or microphone was opened.

The initial cold request failed at 30.552 seconds before any PCM arrived. TTS requests now explicitly allow 120 seconds, matching the existing resource ceiling; discovery and LLM deadlines are unchanged and cancellation remains immediate. A focused startup regression fails before that override and passes afterward. The actual successful repeat takes:

| Measurement | Observation | Scope |
| --- | --- | --- |
| First audio | 8.799 s | Repeat after the failed cold request; cold startup under the new ceiling was not replayed |
| Total delivery / generated duration | 8.814 s / 3.356 s | Delivered-stream RTF 2.627, including request and local file writing |
| PCM frames | 84 | At most 40 ms each, 24 kHz mono signed 16-bit output |
| RMS / absolute peak | 0.1094 / 0.7943 | Finite, non-silent audio; peak remains below clipping |
| Separate loopback STT check | Exact Ukrainian test sentence recovered | File resampled to 16 kHz for this explicit QA check only |

Test sentence: “Це синтетичний голос для локального тесту.” The ASR check receives three partials and its final 0.182 s after input ends. This is an explicit generated-file validation, not generated speech fed into the application's incoming recognition pipeline. The user subsequently listened to the retained WAV and rated it very good. Speaker likeness is therefore accepted by the user for this sample; no objective speaker-similarity score or broader voice-quality claim is inferred.

The WAV is retained under the ignored `macos-app/.build/Assistant-QA/` directory for the user's local review. Writing uses private staging, closes the WAV before readback, checks RIFF/WAVE and exact sample count, then atomically hard-links it into an unused destination. Failures remove only owned staging. The independent review's output-ownership finding is resolved.

VoiceStudio reports the engine as MPS accelerated in a subprocess. Apple `vmmap` reports the parent physical footprint as `1.1G`, lifetime peak `4.2G`, and the TTS sidecar as `2.7G`, lifetime peak `4.3G`. These lifetime peaks can reflect different phases and must not be added or called whole-machine memory. The updated signed review app includes the TTS deadline fix; its executable UUID and web entry match the build.

The bundled OmniVoice loader explicitly places its audio tokenizer on CPU when the main model uses MPS, due to an unsupported tokenizer operation on MPS. The pipeline therefore includes CPU work; the observed delay has not been attributed to individual stages.

This backend delivers chunked PCM for completed sentences; native within-sentence engine streaming was not verified. No synthetic markings were deliberately removed, but watermark detection was not performed. The observed 8.8-second first-audio delay is not evidence of real-time conversational performance. Physical audibility, participant barge-in-to-silence and call routing remain untested; the later BlackHole test measures a digital flush separately.

BlackHole 2ch is installed and enumerates both input and output channels. After the user confirmed no active calls and authorized the isolated virtual-microphone test, its actual output/input path was exercised as documented below. No installed application was launched through desktop control.

Unprivileged Apple GPU inspection returned numeric device/renderer/tiler utilization and allocated-memory counters. The implementation uses the device-utilization counter only when available. Mach CPU/physical-memory counters and their supported ranges are exercised by the new tests. Machine-wide non-free RAM includes file caches and unrelated processes; the MLX process footprint above is the only model-serving physical-memory peak measured here.

### Local service-chain check

A controlled Ukrainian participant question, generated silently with an installed system voice, passes sequentially through live VoiceStudio STT, the actual Copilot controller with the local LLM, and a separate authorized synthesis test. Copilot remains text-only: injected in-memory devices report zero capture starts, zero output frames and no output-device activation. The synthetic recording ID exercises the committed-transcript hook; it does not prove physical capture or a real recording attachment.

| Stage | Observation |
| --- | --- |
| Participant audio | 2.576 s; committed text: “Тобі підходить зустріч завтра вранці.” |
| STT final after input | 0.178 s |
| Controller/LLM, approved 09:00 | 0.522 s; “Так, зустріч завтра о дев’ятій ранку підходить.” |
| Counterfactual approved 07:00 | 0.456 s; “Так, зустріч завтра о сім у ранку підходить.” |
| Separate TTS of the 09:00 suggestion | First audio 8.146 s, total delivery 8.163 s, generated audio 3.581 s in 90 PCM frames, delivered-stream RTF 2.280 |
| Generated-file STT check | Recovers the spoken 09:00 reply correctly; final 0.163 s after input |

The counterfactual test requires the correct time value in words, not a particular grammatical case. The seven-o'clock answer is understandable but awkward Ukrainian; no general fluency claim is made. Context is reset between the two fact sets.

This check exposed inherited studio settings: VoiceStudio's global Max tier selects 64 synthesis steps. Call Capture now requests OmniVoice's documented eight-step Fast preset per request, leaving all global preferences unchanged. Other engines receive no step override. The request carries the selected language; automatic selection omits it. Fixtures verify Ukrainian, non-OmniVoice English and automatic omission. The controller's language forwarding is separately asserted.

A raw eight-step probe returned first audio in 3.140 s, while the final Swift-provider request above took 8.146 s. The probes differ in text, client and warm state; neither is a repeated/calibrated speed comparison. The final result remains too slow to establish real-time conversation. The spoken-time prompt requests words rather than digital clock text, avoiding the original “ноль дев’ять, нуль нуль” rendering.

Stages were run in separate opt-in test invocations. Their process startup gaps are not application end-to-end latency, and the measured stage times must not be presented as barge-in or endpoint-to-audible performance. These service-chain invocations opened no microphone, speaker, BlackHole output or actual call. The final local WAV is retained for review; the user's earlier voice-likeness acceptance applies to the original sample, not an independently reviewed fast-preset comparison.

### Authorized BlackHole hardware check

The user confirmed no active calls and authorized transmitting the existing synthetic test audio. The opt-in `AssistantBlackHoleIntegrationTests` binds the production output adapter to BlackHole's persistent UID and reads that same device through an independent CoreAudio IOProc. It refuses a device already in use and never changes system defaults, device volume or native rate. The actual retained WAV is 48 kHz stereo; the source is 24 kHz mono.

| Measurement / assertion | Final observation |
| --- | --- |
| Tone delivery and channel mapping | 1 kHz reaches both channels; doubling application gain gives exactly 2.0× peak on each channel despite existing hardware attenuation |
| Oversignal and queue cancellation | Amplitude-3 input remains below digital clipping; an old generation is rejected after flush |
| Flush to digital input silence | 24.903 ms in one run; at least five silent tail buffers verified; this is not acoustic or participant barge-in latency |
| Personal-voice WAV loopback | 3.776 s native-rate capture, including the playback tail; final stop leaves zero pending frames and silent input buffers |
| Routing restoration | All three macOS default device IDs unchanged; BlackHole idle afterward, still 48 kHz stereo; installed recording process unchanged |

The first duplex attempt revealed a delayed engine configuration stop while binding an output with a different hardware rate. Startup now waits for a stable configuration within a two-second ceiling and checks device/session ownership after suspension. It never automatically restarts an established failed route. A cancellation regression covers stop and replacement while startup is pending; independent review closed the cleanup/ownership findings. The refreshed review bundle includes this fix and passes signature, executable UUID and web-entry checks.

Read-only inspection found BlackHole's input and output master controls both reporting scalar 0.625 / −24 dB. No control was written. At the resulting captured peak of 0.02435, the live recognizer returned no transcript. An explicitly separate QA copy was resampled to mono 16 kHz and normalized to peak 0.8; it then produced three partials and the exact expected final: “Так, зустріч завтра о дев'ятій ранку підходить.” Final latency after input was 0.163 s. This demonstrates retained speech content after virtual-device transport, **not** recognition at the untouched device level or a participant's ability to hear it. Automatic gain compensation was not added. Production recognition still excludes this application's synthetic output; feeding this generated file to STT was an isolated test only.

The final hardware test passes in 6.648 s. Its WAVs and raw receipts stay in ignored/local QA storage. Ordinary tests skip all hardware/services unless their explicit environment gates are enabled. No meeting app, physical microphone, process tap, system speaker or external call was opened by this check.

### Authorized Google Meet microphone check

With the user's explicit Chrome-control permission, a new empty Google Meet room was created in the personal browser profile. No one was invited; the room showed one participant throughout. The camera was disabled, microphone explicitly switched from the physical input to **BlackHole 2ch (Virtual)**, and Ukrainian (Ukraine) BETA captions enabled. The tested versions were Chrome 158.0.8127.108 on macOS 26.7.3.

The independently gated `explicitMeetingOutputPlaysAuthorizedFileAndStops` test played the already-authorized 3.5805-second personal-voice WAV using the production `NativeConversationOutput` adapter. Playback/drain took 3.683 s, and the complete test passed in 4.151 s. Unlike the isolated readback case, this gate intentionally permits a meeting application already consuming BlackHole. It adds no network requests or device-volume writes itself; the explicitly opened Meet receives the audio through its normal microphone path.

The visible Meet captions progressed from “так” to **“так зустріч завтра о 9 ранку підходить”**. This confirms the actual meeting application's microphone/recognition path received intelligible synthetic speech at the existing −24 dB device setting, without normalizing the source file or changing device controls. Meet's captions are Google's service, not Call Capture's local recognizer. No second endpoint's audio, physical listening, remote capture isolation, assistant panel interaction, autonomous reply, barge-in or participant disclosure flow was validated in this single-participant check.

Afterward the meeting microphone was muted and the call left. Read-only postflight confirmed BlackHole idle, still 48 kHz stereo, unchanged macOS input/output defaults and the original installed recording process still running. The room tab remains available for the user to rejoin. Its private room link and account details are not stored in repository documentation. The test-only addition received independent source review with no findings; ordinary native tests skip it unless `CALLCAPTURE_MEETING_OUTPUT_QA=1` is explicitly supplied alongside the selected BlackHole UID and authorized WAV path. No new production dependency or production code change was needed for this check.

## Acceptance boundary

### Installed application setup

The user explicitly authorized native control, switching versions while no recording was active, and configuring Assisted mode. Preflight found zero active recording rows, zero open audio files and no queued/running jobs. The old process quit via its existing graceful SIGTERM handler. The original 0.1.0 bundle is retained in the canonical personal archive, its contents were verified, and a private online SQLite backup passed integrity checks before installation. All **123 session rows** remain exactly equal to that backup after setup. Generated intermediate application copies were removed after the final installed executable/signature were verified.

An explicit Finder reopen now uses the existing authenticated full-window `/live` path when no windows are visible. It starts no recording, inference, capture or playback. The compact menu panel remains unchanged. Independent source review found no remaining issues; native regression remains **454 pass, 7 opt-in skips, 2 XCTest pass** (461 registered, 84 suites, 3.347 s).

The actual native UI was configured for Ukrainian Assisted mode, the tested 4-bit Josiefied Qwen3 4B model, OmniVoice, the user's previously authorized personal profile, BlackHole output and a separate built-in speaker input device. Physical-microphone passthrough and assistant transcript retention remain off. Short Ukrainian reply instructions were set without importing historical recordings or personal facts. The installed app's **Prepare VAD model** action installed and loaded the 1,063,425-byte compiled Silero model. Native readiness reports **VAD Ready / LLM Ready / Speech Ready**, with zero input/output levels and an empty playback queue while idle.

The selected settings were applied through provider discovery, then verified after closing/reopening the native window: Assisted, Ukrainian, authorized voice and the enabled Start button remain. No assistant or recording Start/Speak action was performed during this setup. Configuration is retained in the current application run; durable provider preferences across full application restarts are not implemented. The saved personal profile's identifier/name remains outside repository documentation.

Initial launches spent approximately 116 s and 84 s synchronously reading the pre-existing Keychain credentials before finishing initialization. A process sample and launch logs identify `SettingsManager.loadAll → SecItemCopyMatching` on the main thread. Credentials were neither printed, rewritten nor removed to avoid this delay. This is a known startup limitation, not speech-model latency; it was not fixed by weakening Keychain access. The compact nonactivating panel also proved unreliable for native automation, so setup used the existing standard window; no capture-privacy flag was removed.

That startup limitation was subsequently addressed by [noninteractive credential reads and stable local signing](keychain-access-fix.md). The final installed restart opened without observed password dialogs; the local voice/models were restored and all readiness indicators are Ready. Saved cloud keys remain protected and require an explicit idle-only Unlock action. The linked report separates the read-only probe, source regressions and installed verification.

| Requirement | Implementation / fixture evidence | Live acceptance |
| --- | --- | --- |
| Preserve existing recorder/transcriber | Full Swift and Python regressions pass; separate assistant lifecycle | Physical capture after this change not exercised |
| Dynamic VoiceStudio models and stable profile IDs | Discovery, protocol, PCM and authentication fixtures pass | Actual discovery/synthesis pass; user listened and accepted likeness for the test sample |
| Virtual microphone output | UID-bound native playback, conversion, bounded queues and flush implemented | Actual BlackHole loopback, relative gain, flush/stop pass; Google Meet receives the personal-voice WAV and captions it correctly; a second participant's audibility remains unverified |
| Remote input without own synthetic feedback | Native source split and process exclusion implemented | Acoustic/remote echo and actual tap behavior not exercised |
| Copilot, approval, participant acknowledgment and takeover | Control/state/cancellation/session regressions pass; actual controller/local LLM handles committed synthetic transcripts without audio-device activation | Physical capture, call-side audibility and participant flow not exercised |
| Local-only provider paths | Loopback validation and real HTTP/WS redirect-refusal tests pass | Both servers bound only to IPv4 loopback; batch/streaming STT, LLM generation/cancellation and personal-voice synthesis succeed with offline runtime flags |
| Model/dependency licenses | Versioned metadata registry and source links present; no new packages | Exact downloaded model/quant/tokenizer terms depend on selection |
| Performance | Instrumentation, fixture timing and system counters available | Single STT/LLM/TTS observations and process footprint peaks above; full conversation latency, percentiles and model comparisons remain unmeasured |

Meet in Chrome has the limited microphone/caption result above; full two-participant compatibility is not claimed. Zoom, Meet in Safari, FaceTime, Phone/Continuity, Teams and Slack Huddles remain **not tested**. The initial voice-ownership checkbox is a user authorization, not an independently verified backend ownership credential.

The rolling context retains bounded source evidence; automatic semantic summaries, a dedicated semantic end-of-turn model and automatic expiry of existing recordings are not implemented. Assistant transcript retention is an independent opt-in. Translation, persistent cross-session memory, additional runtime adapters and a dedicated virtual driver remain phase 7.

## Next validation action

The earlier second-participant test was deferred; the user subsequently resumed testing by supplying an active Meet and reporting simultaneous text/speech interruption. The token-limit investigation below addresses that report. Participant audibility, remote-only recognition and full application-control acceptance remain separate from protocol regressions and require observed results. Model-comparison batches require their own execution choice. Recording remains independent of assistant failures.

### Simultaneous text and speech cutoff

The actual failed sandbox used a 160-token reply budget. A controlled local reproduction with the same prompt and seed returned `finish_reason: length`, 161 SSE events and 286 characters in 2.117 seconds, cutting a word. At 512 tokens it returned `stop`, 225 events and 390 characters in 2.435 seconds. These are single observations, not latency percentiles or a language-quality evaluation.

The parser's fatal handling of a normal token-budget completion discarded queued text, then the controller stopped capture and muted playback. The fix preserves accepted text, returns to Listening with an actionable warning, and retains only fully played sentences in spoken context. It never synthesizes an unfinished tail. The default is 512 tokens; cancellation, tool calls and malformed/incomplete transport retain their fail-closed behavior.

Final regression: **459 passed / seven opt-in skipped**, 466 registered tests in 84 suites, 3.362 seconds, plus **two XCTest passed**. The actual production Swift LLM adapter separately passed English/Ukrainian fact-sensitive generation, cancellation and recovery against the selected local 4B server. Code review is clear. The repackaged 0.3.0 application was installed with executable UUID `8C796F08-5BEF-3A4F-A6D7-9BC4723AFFAB`; installed executable/web entry and deep/strict signature checks passed. A fresh consistent SQLite backup and previous bundle were retained before replacement; preflight found 123 sessions, no active recordings and no pending/running jobs.

The native panel was restored to the user's selected Ukrainian sandbox, local 4B model, OmniVoice personal profile, BlackHole output and independent built-in speaker input. Reply budget 512, voice authorization, prior transcript-retention choice and conversation instructions were visibly verified. No provider/model download or system audio-routing change was made for this fix. The supplied meeting was later reopened with BlackHole selected and camera disabled. An explicitly started sandbox generated its initial disclosure (first audio 8.996 s, delivered-stream real-time factor 2.10), but Chrome then became unavailable and no Chrome process remained. Emergency stop was visibly verified as Stopped, output level zero and queue 0.00 s. Provider/model selections remain ready; participant awareness must be acknowledged again before Start. No repeated participant reply was observed, so this installed fix is not yet claimed to pass end-to-end.

### Opening announcement removed at the user's request

The automatic English/Ukrainian opening announcement and its `Spoken before listening` panel notice were subsequently removed. This supersedes the earlier automatic-disclosure behavior and its startup timing observations. Sandbox still requires an explicit Start, voice authorization and participant acknowledgment. It opens input after normal provider/device initialization without requesting speech synthesis or inserting an introductory transcript line.

Regressions first reproduced the unwanted English/Ukrainian startup speech and UI notice, then passed after removal. Full native regression remains 459 passed and seven opt-in skipped (466 registered, 84 suites, 3.362 seconds), plus two XCTest cases; all 171 web tests and the web build pass. Setup cancellation and stalled explicit playback remain covered, as does token-limit recovery without an introductory sentence. Source review found no issues. The installed bundle's executable UUID is `2505B318-0923-3BA3-B85E-1636FA8A409C`; binary/web matching and deep/strict signature checks passed. The previous application and a consistent 123-session SQLite backup are retained. No call-side repeat was made for this removal.
