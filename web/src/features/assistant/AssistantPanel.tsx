import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { ApiError, apiGet, apiSend, errorText } from "../../api/client";
import { AssistantReadouts } from "./AssistantReadouts";
import { AssistantSettings } from "./AssistantSettings";
import { speechMode, type Action, type AssistantConfiguration, type AssistantSnapshot } from "./types";
import "./assistant.css";

const path = "/api/assistant";
const key = ["assistant"] as const;
const unsupported = (error: unknown) => error instanceof ApiError && error.status === 404;
const inactive = (state: AssistantSnapshot["state"]) => state === "idle" || state === "stopped" || state === "error";

export function AssistantPanel({ compact = false }: { compact?: boolean }) {
  const [open, setOpen] = useState(false);
  const [draft, setDraft] = useState<AssistantConfiguration | null>(null);
  const [edited, setEdited] = useState<string | null>(null);
  const [approval, setApproval] = useState<{ text: string; suggestion: string } | null>(null);
  const [pending, setPending] = useState<Action | null>(null);
  const [actionError, setActionError] = useState("");
  const requestID = useRef(0);
  // A replacement panel shares this cache, so retire this panel's commands at unmount.
  useLayoutEffect(() => () => { requestID.current++; }, []);
  const speechToken = useRef<HTMLInputElement>(null);
  const llmToken = useRef<HTMLInputElement>(null);
  const id = useId();
  const client = useQueryClient();
  const query = useQuery({
    queryKey: key, queryFn: () => apiGet<AssistantSnapshot>(path),
    refetchInterval: (q) => open && !unsupported(q.state.error) ? 500 : false,
  });
  const s = query.data;
  const active = s && !inactive(s.state);
  const c = s && (active ? s.configuration : draft ?? { ...s.configuration, participantsAware: false });
  useEffect(() => { setApproval(null); }, [s?.suggestion, active]);
  useEffect(() => { setEdited(null); }, [active]);
  const text = edited ?? s?.suggestion ?? "";
  const approved = approval !== null && approval.text === text && approval.suggestion === s?.suggestion;
  const canSpeak = active && (s.configuration.mode === "manual" || s.configuration.mode === "assisted");
  const readyToSpeak = canSpeak && !s.muted && s.configuration.voiceAuthorized &&
    !["initializing", "manualTakeover", "paused"].includes(s.state) && text.trim() && text.length <= 4000 &&
    (s.configuration.mode === "manual" || approved);
  const readyToStart = c && (!speechMode(c.mode) || (c.voiceAuthorized && c.voiceID && c.ttsModel && c.outputUID)) &&
    (c.mode !== "sandbox" || c.participantsAware);

  async function send(action: Action) {
    if ((pending && action !== "emergency-stop") || (action === "speak" && !readyToSpeak) || (action === "start" && !readyToStart)) return;
    const issued = ++requestID.current;
    setPending(action);
    setActionError("");
    const configAction = action === "start" || action === "discover";
    const payload = {
      action,
      ...(configAction && c ? { configuration: { ...c, participantsAware: action === "start" && c.participantsAware },
        speechToken: speechToken.current?.value || undefined, llmToken: llmToken.current?.value || undefined } : {}),
      ...(action === "speak" ? { text, approved: s?.configuration.mode === "assisted" && approved } : {}),
      ...(action === "mute" ? { muted: !s?.muted } : {}),
    };
    if (configAction) {
      if (speechToken.current) speechToken.current.value = "";
      if (llmToken.current) llmToken.current.value = "";
    }
    if (action !== "discover") setApproval(null);

    try {
      const result = await apiSend<AssistantSnapshot>("POST", path, payload);
      if (issued !== requestID.current) return;
      await client.cancelQueries({ queryKey: key });
      if (issued !== requestID.current) return;
      client.setQueryData(key, result);
      if (configAction || action === "stop" || action === "emergency-stop") {
        setDraft({ ...result.configuration, participantsAware: false });
      }
      if (action === "start" || action === "stop" || action === "emergency-stop") setEdited(null);
      if (action === "speak") {
        const afterSpeech = result.configuration.mode === "manual" ? "" : null;
        setEdited((current) => current === edited ? afterSpeech : current);
      }
    } catch (error) {
      if (issued === requestID.current) setActionError(errorText(error));
    } finally {
      if (issued === requestID.current) setPending(null);
    }
  }

  if (unsupported(query.error) && !s) return null;
  const settings = s && c && <AssistantSettings configuration={c} snapshot={s} locked={!!active || !!pending}
    change={(changes) => { setDraft({ ...c, ...changes }); setApproval(null); }}
    speechToken={speechToken} llmToken={llmToken} discover={() => void send("discover")} prepareVAD={() => void send("prepare-vad")} />;
  const button = (label: string, action: Action, disabled = false, primary = false) =>
    <button type="button" className={"btn btn--small" + (primary ? " btn--primary" : "")}
      disabled={!!pending || disabled} onClick={() => void send(action)}>{label}</button>;

  return <section className={"asst" + (compact ? " asst--compact" : "")} aria-label="AI Assistant">
    <header className="asst-head">
      <button type="button" className="asst-expand" aria-expanded={open} aria-controls={id} onClick={() => setOpen(!open)}>
        <span aria-hidden="true">{open ? "▾" : "▸"}</span> AI Assistant
      </button>
      {s && <span className="asst-state">{s.state === "manualTakeover" ? "Manual takeover" : s.state}{s.muted && " · muted"}</span>}
      <button type="button" className="btn btn--small btn--danger" onClick={() => void send("emergency-stop")}>Emergency stop</button>
    </header>
    {actionError && <p className="notice notice--warn" role="alert">{actionError}</p>}
    {s?.error && <p className="notice notice--warn" role="alert">{s.error}</p>}
    <div hidden={!open} id={id}>
      {open && !s && <p className="empty">{query.error ? errorText(query.error) : "Loading assistant…"}</p>}
      {open && s && c && <>
        {compact ? <details className="asst-group"><summary>Session settings · {c.mode}</summary>{settings}</details> : settings}
        {c.mode === "recording" && <p className="notice">Use the recording control to start or stop the recorder.</p>}
        {!active && speechMode(c.mode) && (!c.voiceID || !c.ttsModel || !c.outputUID) &&
          <p className="notice">Open local services and audio routing to discover voices and models, then choose a voice, speech model and output device.</p>}
        <div className="asst-actions">
          {active ? <>
            {button("Stop assistant", "stop")}
            {s.state === "paused" || s.state === "manualTakeover" ? button("Resume", "resume") : button("Pause", "pause", s.state === "initializing")}
            {speechMode(s.configuration.mode) && <>
              {button(s.muted ? "Unmute" : "Mute", "mute", ["paused", "manualTakeover", "initializing"].includes(s.state))}
              {button("Take over", "takeover", ["manualTakeover", "initializing"].includes(s.state))}
            </>}
          </> : button(c.mode === "recording" ? "Use recording only" : "Start assistant", "start", !readyToStart, true)}
        </div>
        {(canSpeak || s.suggestion || c.mode === "copilot" || c.mode === "assisted") && <div className="asst-reply">
          <label>{canSpeak && s.configuration.mode === "manual" ? "Text to speak" : "Suggested reply"}
            <textarea className="field" rows={2} value={text} maxLength={4000} onChange={(e) => { setEdited(e.target.value); setApproval(null); }} />
          </label>
          {s.suggestion && edited !== null && edited !== s.suggestion && <button className="btn btn--small btn--quiet" type="button"
            onClick={() => { setEdited(null); setApproval(null); }}>Use latest suggestion</button>}
          {canSpeak && s.configuration.mode === "assisted" && <label className="asst-check">
            <input type="checkbox" checked={approved} disabled={!text.trim() || !!pending} onChange={(e) => setApproval(e.target.checked ? { text, suggestion: s.suggestion } : null)} />
            I approve this exact reply for speech.
          </label>}
          {canSpeak && button("Speak", "speak", !readyToSpeak, true)}
        </div>}
        <AssistantReadouts snapshot={s} />
      </>}
    </div>
  </section>;
}
