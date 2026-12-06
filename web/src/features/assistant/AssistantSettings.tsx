import type { RefObject } from "react";
import { speechMode, type AssistantConfiguration, type AssistantMode, type AssistantSnapshot } from "./types";

type Choice = readonly [value: string, label: string];

function Select({ label, value, choices, onChange }: {
  label: string; value: string; choices: readonly Choice[]; onChange: (value: string) => void;
}) {
  return <label>{label}
    <select className="field" value={value} onChange={(event) => onChange(event.target.value)}>
      {value && !choices.some(([id]) => id === value) && <option value={value}>{value} (unavailable)</option>}
      {choices.map(([id, name]) => <option key={id} value={id}>{name}</option>)}
    </select>
  </label>;
}

const modes: readonly Choice[] = [
  ["recording", "Recording only"], ["copilot", "Copilot · suggestions only"], ["manual", "Manual speech"],
  ["assisted", "Assisted · approve each reply"], ["sandbox", "Autonomous sandbox"],
];

interface SettingsProps {
  configuration: AssistantConfiguration;
  snapshot: AssistantSnapshot;
  change: (changes: Partial<AssistantConfiguration>) => void;
  locked: boolean;
  speechToken: RefObject<HTMLInputElement>;
  llmToken: RefObject<HTMLInputElement>;
  discover: () => void;
  prepareVAD: () => void;
}

export function AssistantSettings({ configuration: c, snapshot, change, locked, speechToken, llmToken, discover, prepareVAD }: SettingsProps) {
  const speaking = speechMode(c.mode);
  const devices = (items: typeof snapshot.outputDevices): Choice[] => items.map(({ uid, name }) => [uid, name]);
  const models = (items: typeof snapshot.llmModels): Choice[] => items.map(({ id }) => [id, id]);

  return <fieldset disabled={locked} className="asst-settings">
    <legend className="visually-hidden">Session settings</legend>
    <div className="asst-grid">
      <Select label="Operating mode" value={c.mode} choices={modes} onChange={(value) => {
        const mode = value as AssistantMode;
        change({ mode, participantsAware: false, voiceAuthorized: false,
          sttProvider: mode === "copilot" ? c.sttProvider : "voicestudio",
          microphoneRoute: speechMode(mode) ? c.microphoneRoute : "off" });
      }} />
      <Select label="Language" value={c.language} choices={[[ "en", "English" ], [ "uk", "Ukrainian" ], [ "auto", "Automatic" ]]}
        onChange={(value) => change({ language: value as typeof c.language })} />
    </div>
    {c.mode !== "recording" && <>
      <details className="asst-group">
        <summary>Local services and audio routing</summary>
        <div className="asst-grid">
          <label>VoiceStudio URL (loopback)<input className="field" type="url" value={c.speechURL} onChange={(e) => change({ speechURL: e.target.value, voiceAuthorized: false })} /></label>
          <label>Local LLM URL (loopback)<input className="field" type="url" value={c.llmURL} onChange={(e) => change({ llmURL: e.target.value })} /></label>
          <label>Speech token (optional)<input ref={speechToken} type="password" className="field" autoComplete="new-password" placeholder="Leave blank to keep saved token" /></label>
          <label>LLM token (optional)<input ref={llmToken} type="password" className="field" autoComplete="new-password" placeholder="Leave blank to keep saved token" /></label>
        </div>
        <div className="asst-actions">
          <button type="button" className="btn btn--small" onClick={discover}>Discover providers</button>
          <button type="button" className="btn btn--small" onClick={prepareVAD}>Prepare VAD model</button>
        </div>
        <div className="asst-grid">
          <Select label="Input source" value={c.inputSource} choices={[[ "remote", "Remote participants" ], [ "microphone", "Microphone" ]]} onChange={(value) => change({ inputSource: value as typeof c.inputSource })} />
          <Select label="Incoming call device" value={c.inputOutputUID} choices={[[ "", "System output device" ], ...devices(snapshot.outputDevices)]} onChange={(inputOutputUID) => change({ inputOutputUID })} />
          <Select label="Physical microphone" value={c.microphoneUID} choices={[[ "", "None" ], ...devices(snapshot.inputDevices)]} onChange={(microphoneUID) => change({ microphoneUID })} />
          <label>Remote process ID (optional)<input className="field" type="number" min={1} max={2147483647} value={c.processID ?? ""}
            onChange={(e) => change({ processID: e.target.value ? Number(e.target.value) : undefined })} /></label>
          {speaking && <>
            <Select label="Speech output device" value={c.outputUID} choices={[[ "", "Select an output device" ], ...devices(snapshot.outputDevices)]} onChange={(outputUID) => change({ outputUID })} />
            <Select label="Microphone routing" value={c.microphoneRoute} choices={[[ "off", "Off" ], [ "mix", "Mix with assistant" ], [ "exclusive", "Takeover only" ]]} onChange={(value) => change({ microphoneRoute: value as typeof c.microphoneRoute })} />
            <label>Speech gain<input className="field" type="number" min={0} max={1} step={0.05} value={c.gain} onChange={(e) => change({ gain: Number(e.target.value) })} /></label>
          </>}
          {c.mode !== "manual" && <>
            <Select label="Speech recognition" value={c.sttProvider} choices={c.mode === "copilot" ? [["voicestudio", "VoiceStudio streaming"], ["existing-live", "Existing live transcript"]] : [["voicestudio", "VoiceStudio streaming"]]} onChange={(value) => change({ sttProvider: value as typeof c.sttProvider })} />
            <Select label="Language model provider" value={c.llmProvider} choices={[["local-openai", "Local OpenAI-compatible"]]} onChange={() => change({ llmProvider: "local-openai" })} />
            <Select label="Instruction model" value={c.llmModel} choices={[[ "", "Select a discovered model" ], ...models(snapshot.llmModels)]} onChange={(llmModel) => change({ llmModel })} />
          </>}
          {speaking && <>
            <Select label="Speech model" value={c.ttsModel} choices={[[ "", "Select a discovered model" ], ...models(snapshot.speechModels)]} onChange={(ttsModel) => change({ ttsModel, voiceAuthorized: false })} />
            <Select label="Voice profile" value={c.voiceID} choices={[[ "", "Select a discovered voice" ], ...snapshot.voices.map(({ id, name, language }): Choice => [id, [name, language, id].filter(Boolean).join(" · ")])]} onChange={(voiceID) => change({ voiceID, voiceAuthorized: false })} />
          </>}
        </div>
      </details>
      <details className="asst-group">
        <summary>Instructions and session settings</summary>
        <div className="asst-grid">
          {([["objective", "Objective / instructions"], ["persona", "Persona"], ["approvedFacts", "Approved facts"], ["notes", "Session notes"]] as const).map(([key, label]) => <label key={key}>{label}
            <textarea className="field" rows={2} maxLength={4000} value={c[key]} onChange={(e) => change({ [key]: e.target.value })} />
          </label>)}
          {([["endpointMilliseconds", "End-of-turn silence (ms)", 250, 2500], ["contextWindow", "Context window (tokens)", 1024, 32768], ["maxTokens", "Maximum reply tokens", 16, 512]] as const).map(([key, label, min, max]) => <label key={key}>{label}
            <input className="field" type="number" min={min} max={max} value={c[key] || ""} onChange={(e) => change({ [key]: Number(e.target.value) })} />
          </label>)}
        </div>
        <label className="asst-check"><input type="checkbox" checked={c.retainTranscript} onChange={(e) => change({ retainTranscript: e.target.checked })} />Retain assistant transcript after this session</label>
      </details>
    </>}
    {speaking && <label className="asst-check"><input type="checkbox" checked={c.voiceAuthorized} onChange={(e) => change({ voiceAuthorized: e.target.checked })} />I am authorized to use the selected voice.</label>}
    {c.mode === "sandbox" && <label className="asst-check"><input type="checkbox" checked={c.participantsAware} onChange={(e) => change({ participantsAware: e.target.checked })} />Every participant knows this is an AI-assisted test.</label>}
  </fieldset>;
}
