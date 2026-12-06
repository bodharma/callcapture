import type { AssistantSnapshot } from "./types";

const sourceNames = {
  synthetic: "Assistant · synthetic", microphone: "Human · microphone",
  remote: "Human · remote", outgoing: "Outgoing audio",
};

export function AssistantReadouts({ snapshot: s }: { snapshot: AssistantSnapshot }) {
  return <>
    <details className="asst-group">
      <summary>Assistant transcript ({s.transcript.length})</summary>
      <ol className="asst-transcript">
        {s.transcript.map((line) => <li key={line.id}><strong>{sourceNames[line.source]}</strong> {line.text}</li>)}
        {s.partial && <li><em>{sourceNames[s.configuration.inputSource]} · partial</em> {s.partial}</li>}
      </ol>
      {!s.transcript.length && !s.partial && <p className="empty">No turns yet.</p>}
    </details>
    <details className="asst-group">
      <summary>Readiness and measurements</summary>
      <dl className="asst-metrics">
        {Object.entries(s.readiness).map(([name, ready]) => <div key={name}><dt>{name.toUpperCase()}</dt><dd>{ready ? "Ready" : "Not ready"}</dd></div>)}
        {s.serviceVersion && <div><dt>VoiceStudio version</dt><dd>{s.serviceVersion}</dd></div>}
        <div><dt>Input level</dt><dd><meter aria-label="Input level" min={0} max={1} value={s.inputLevel} /></dd></div>
        <div><dt>Output level</dt><dd><meter aria-label="Output level" min={0} max={1} value={s.outputLevel} /></dd></div>
        <div><dt>Output queue</dt><dd>{s.queueSeconds.toFixed(2)} s</dd></div>
        <div><dt>App process CPU</dt><dd>{s.processCPUPercent.toFixed(1)}%</dd></div>
        <div><dt>App process RSS</dt><dd>{s.residentMemoryMB.toFixed(0)} MiB · peak {s.peakResidentMemoryMB.toFixed(0)} MiB</dd></div>
        <div><dt>System GPU load</dt><dd>{s.resources?.gpuUtilizationPercent == null ? "Not measured" : `${s.resources.gpuUtilizationPercent.toFixed(1)}%`}</dd></div>
        {s.resources?.systemCPUPercent != null && <div><dt>System CPU</dt><dd>{s.resources.systemCPUPercent.toFixed(1)}%</dd></div>}
        {s.resources?.systemUsedMemoryMB != null && <div><dt>System non-free RAM (includes caches)</dt>
          <dd>{s.resources.systemUsedMemoryMB.toFixed(0)} MiB{s.resources.peakSystemUsedMemoryMB != null && ` · peak ${s.resources.peakSystemUsedMemoryMB.toFixed(0)} MiB`}</dd></div>}
        {Object.entries(s.metrics).map(([name, metric]) => {
          const format = (value: number) => {
            if (name === "tts_real_time_factor") return value.toFixed(2) + "×";
            if (name === "dropped_audio_frames") return value.toFixed(0) + " frames";
            return (value * 1000).toFixed(1) + " ms";
          };
          return <div key={name}><dt>{name.replaceAll("_", " ")} (n={metric.count})</dt>
            <dd>{(["latest", "p50", "p95", "p99"] as const).flatMap((key) =>
              metric[key] == null ? [] : [key + " " + format(metric[key])]).join(" · ")}</dd>
          </div>;
        })}
      </dl>
    </details>
  </>;
}
