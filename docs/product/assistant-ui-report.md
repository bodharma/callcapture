# AI Assistant web panel

The Live page exposes the assistant before a recording starts. The full and compact layouts leave Emergency stop visible with the panel closed. Opening the panel reads session state every 500 ms. Starting a session, preparing VAD, discovering providers, sending speech and stopping are explicit actions.

| Check | Result |
| --- | --- |
| Web regression suite, `cd web && npm test` | 171 of 171 tests passed across 18 files with Node 26.0.0. |
| Assistant tests | Ten passed. They cover the idle Live page, Copilot, manual speech, preserving the next reply while speech submission is pending, per-reply approval, per-start sandbox acknowledgment, emergency stop during a pending start in the same panel and after switching layouts with a shared query cache, poll-safe edits and write-only credentials, and reporting measured percentiles and partial speech. |
| Production build, `cd web && npm run build` | TypeScript and Vite passed. |
| API contract | Checked the request fields, enum strings, optional fields and response units against the Swift routes and Codable types. The panel sends “Objective / instructions” as `objective`. Each speech action uses the running session's mode. |

The React tests use rendered components and mocked loopback API responses. They establish browser-side action gating and request payloads. Visual inspection in a running WebView, Keychain writes, actual model output and hardware routing require separate runtime verification.
