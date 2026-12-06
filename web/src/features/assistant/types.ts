export type AssistantMode = "recording" | "copilot" | "manual" | "assisted" | "sandbox";
export type AssistantState = "idle" | "initializing" | "listening" | "thinking" | "speaking" | "interrupted" | "manualTakeover" | "paused" | "error" | "stopped";
export type AudioSource = "remote" | "microphone" | "synthetic" | "outgoing";

export interface AssistantConfiguration {
  mode: AssistantMode;
  speechURL: string;
  llmURL: string;
  inputOutputUID: string;
  microphoneUID: string;
  outputUID: string;
  processID?: number;
  inputSource: "remote" | "microphone";
  sttProvider: "voicestudio" | "existing-live";
  llmProvider: "local-openai";
  ttsModel: string;
  llmModel: string;
  voiceID: string;
  language: "en" | "uk" | "auto";
  objective: string;
  persona: string;
  approvedFacts: string;
  notes: string;
  voiceAuthorized: boolean;
  participantsAware: boolean;
  microphoneRoute: "off" | "mix" | "exclusive";
  endpointMilliseconds: number;
  contextWindow: number;
  maxTokens: number;
  gain: number;
  retainTranscript: boolean;
}

interface Device { uid: string; name: string }
interface Model { id: string }
interface Metric { count: number; latest: number; p50?: number; p95?: number; p99?: number }

export interface AssistantSnapshot {
  configuration: AssistantConfiguration;
  state: AssistantState;
  error?: string;
  partial: string;
  suggestion: string;
  muted: boolean;
  serviceVersion?: string;
  voices: { id: string; name: string; language?: string }[];
  speechModels: Model[];
  llmModels: Model[];
  readiness: Record<string, boolean>;
  transcript: { id: string; source: AudioSource; text: string; timestamp: number }[];
  metrics: Record<string, Metric>;
  inputLevel: number;
  outputLevel: number;
  queueSeconds: number;
  inputDevices: Device[];
  outputDevices: Device[];
  residentMemoryMB: number;
  peakResidentMemoryMB: number;
  processCPUPercent: number;
  resources?: {
    systemCPUPercent?: number | null;
    gpuUtilizationPercent?: number | null;
    systemUsedMemoryMB?: number | null;
    peakSystemUsedMemoryMB?: number | null;
  };
}

export type Action = "discover" | "start" | "stop" | "emergency-stop" | "speak" | "mute" | "takeover" | "pause" | "resume" | "prepare-vad";
export const speechMode = (mode: AssistantMode) => mode === "manual" || mode === "assisted" || mode === "sandbox";
