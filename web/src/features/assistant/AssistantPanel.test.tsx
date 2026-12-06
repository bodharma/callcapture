import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { describe, expect, it, vi } from "vitest";
import { mockApi } from "../../test/api";
import { renderAt } from "../../test/render";
import { AssistantPanel } from "./AssistantPanel";
import type { Action, AssistantConfiguration, AssistantMode, AssistantSnapshot } from "./types";

function fixture(mode: AssistantMode, state: AssistantSnapshot["state"]): AssistantSnapshot {
  return {
    configuration: { mode, speechURL: "http://localhost:3900", llmURL: "http://localhost:11434/v1",
      inputOutputUID: "", microphoneUID: "", outputUID: "loop", inputSource: "remote", sttProvider: "voicestudio",
      llmProvider: "local-openai", ttsModel: "local-tts", llmModel: "local-instruct", voiceID: "voice",
      language: "en", objective: "", persona: "", approvedFacts: "", notes: "", voiceAuthorized: true,
      participantsAware: false, microphoneRoute: "off", endpointMilliseconds: 700, contextWindow: 4096,
      maxTokens: 160, gain: 0.8, retainTranscript: false },
    state, partial: "", suggestion: "Here is a reply.", muted: false, voices: [{ id: "voice", name: "Local voice" }],
    serviceVersion: "1.2.3", speechModels: [{ id: "local-tts" }], llmModels: [{ id: "local-instruct" }],
    readiness: { speech: true, llm: true, vad: true }, transcript: [], metrics: {}, inputLevel: 0,
    outputLevel: 0, queueSeconds: 0, inputDevices: [], outputDevices: [{ uid: "loop", name: "Virtual audio" }],
    residentMemoryMB: 10, peakResidentMemoryMB: 12, processCPUPercent: 0,
  };
}

interface Request { action: Action; text?: string; approved?: boolean; configuration?: AssistantConfiguration; speechToken?: string; llmToken?: string }
function mount(s: AssistantSnapshot, respond?: (request: Request) => AssistantSnapshot | Promise<AssistantSnapshot>, compact = false) {
  const posts: Request[] = [];
  vi.stubGlobal("fetch", vi.fn(async (url: string, init: RequestInit) => {
    expect(url).toEqual("/api/assistant");
    if (init.method === "POST") {
      const request = JSON.parse(String(init.body)) as Request;
      posts.push(request);
      return Response.json(respond ? await respond(request) : s);
    }
    return Response.json(s);
  }));
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const view = render(<QueryClientProvider client={client}><AssistantPanel compact={compact} /></QueryClientProvider>);
  return { posts, client, unmount: view.unmount };
}

async function expand() {
  fireEvent.click(screen.getByRole("button", { name: "AI Assistant" }));
  const settings = screen.queryByText(/^Session settings · /);
  if (settings) fireEvent.click(settings);
  await screen.findByLabelText("Operating mode");
}
const btn = (name: string) => screen.getByRole<HTMLButtonElement>("button", { name });

describe("AI Assistant", () => {
  it("is reachable on the Live page before a meeting starts", async () => {
    mockApi({ "/api/live": { active: false }, "/api/assistant": fixture("copilot", "idle") });
    renderAt("/live");
    await screen.findByText(/No live meeting is running/);
    await expand();
    expect(btn("Start assistant")).toBeTruthy();
  });

  it("renders measured percentiles and distinguishes partial human speech from synthetic turns", async () => {
    const s = fixture("assisted", "listening");
    s.metrics = { tts_first_audio: { count: 7, latest: 0.25, p50: 0.2 } };
    s.resources = { systemCPUPercent: 12.5, gpuUtilizationPercent: 42, systemUsedMemoryMB: 8192, peakSystemUsedMemoryMB: 9000 };
    s.partial = "I'm still speaking";
    s.transcript = [{ id: "t1", source: "synthetic", text: "Acknowledged.", timestamp: 3 }];
    mount(s);
    await expand();
    fireEvent.click(screen.getByText("Assistant transcript (1)"));
    fireEvent.click(screen.getByText("Readiness and measurements"));
    expect(screen.getByText("Human · remote · partial")).toBeTruthy();
    expect(screen.getByText("Assistant · synthetic")).toBeTruthy();
    expect(screen.getByText("latest 250.0 ms · p50 200.0 ms")).toBeTruthy();
    expect(screen.queryByText(/p95|p99/)).toBeNull();
    expect(screen.getByText("42.0%")).toBeTruthy();
    expect(screen.getByText("12.5%")).toBeTruthy();
    expect(screen.getByText("System non-free RAM (includes caches)")).toBeTruthy();
    expect(screen.getByText("8192 MiB · peak 9000 MiB")).toBeTruthy();
  });

  it("opens in Copilot without activating or transmitting a reply", async () => {
    const { posts } = mount(fixture("copilot", "listening"));
    expect(btn("AI Assistant").getAttribute("aria-expanded")).toBe("false");
    await expand();
    fireEvent.change(screen.getByRole("textbox", { name: "Suggested reply" }), { target: { value: "Private note" } });
    expect(screen.queryByRole("button", { name: "Speak" })).toBeNull();
    expect(posts).toEqual([]);
  });

  it("requires fresh assisted approval after editing and after a new suggestion arrives", async () => {
    const snapshot = fixture("assisted", "listening");
    const { posts, client } = mount(snapshot);
    await expand();
    const approve = screen.getByRole<HTMLInputElement>("checkbox", { name: /approve this exact reply/ });
    const reply = screen.getByRole<HTMLTextAreaElement>("textbox", { name: "Suggested reply" });
    expect(btn("Speak").disabled).toBe(true);
    fireEvent.click(approve);
    expect(btn("Speak").disabled).toBe(false);
    fireEvent.change(reply, { target: { value: "My edited reply" } });
    expect(approve.checked).toBe(false);
    fireEvent.click(approve);
    await act(async () => {
      snapshot.suggestion = "A new reply.";
      client.setQueryData(["assistant"], { ...snapshot });
    });
    await waitFor(() => expect(approve.checked).toBe(false));
    expect(reply.value).toBe("My edited reply");
    fireEvent.click(btn("Speak"));
    expect(posts).toEqual([]);
    fireEvent.click(approve);
    fireEvent.click(btn("Speak"));
    await waitFor(() => expect(posts).toEqual([{ action: "speak", text: "My edited reply", approved: true }]));
  });

  it("requires current sandbox participant acknowledgment and voice authorization", async () => {
    const s = fixture("sandbox", "idle");
    s.configuration.participantsAware = true;
    s.configuration.voiceAuthorized = false;
    const { posts } = mount(s);
    await expand();
    expect(screen.queryByText(/Spoken before listening/)).toBeNull();
    expect(btn("Start assistant").disabled).toBe(true);
    fireEvent.click(screen.getByRole("checkbox", { name: /authorized to use/ }));
    expect(btn("Start assistant").disabled).toBe(true);
    fireEvent.click(screen.getByRole("checkbox", { name: /Every participant/ }));
    fireEvent.click(btn("Start assistant"));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ action: "start", configuration: { mode: "sandbox", participantsAware: true, voiceAuthorized: true } });
    await waitFor(() => expect(screen.getByRole<HTMLInputElement>("checkbox", { name: /Every participant/ }).checked).toBe(false));
  });

  it("interrupts a pending start from the collapsed compact panel and ignores its late response", async () => {
    let finishStart!: (s: AssistantSnapshot) => void;
    const s = fixture("copilot", "idle");
    const { posts } = mount(s, (request) => request.action === "start"
      ? new Promise<AssistantSnapshot>((resolve) => { finishStart = resolve; }) : { ...s, state: "stopped" }, true);
    await expand();
    fireEvent.click(btn("Start assistant"));
    await waitFor(() => expect(posts[0]?.action).toBe("start"));
    fireEvent.click(btn("AI Assistant"));
    fireEvent.click(btn("Emergency stop"));
    await screen.findByText("stopped");
    await act(async () => { finishStart({ ...s, state: "speaking" }); });
    expect(posts.map((p) => p.action)).toEqual(["start", "emergency-stop"]);
    expect(screen.getByText("stopped")).toBeTruthy();
  });

  it("keeps the remounted panel stopped after the old panel's start completes", async () => {
    const s = fixture("manual", "idle");
    let finishStart!: (result: AssistantSnapshot) => void;
    const { client, unmount, posts } = mount(s, (request) => {
      if (request.action === "start") return new Promise<AssistantSnapshot>((resolve) => { finishStart = resolve; });
      s.state = "stopped";
      return s;
    });
    await expand();
    fireEvent.click(btn("Start assistant"));
    await waitFor(() => expect(posts[0]?.action).toBe("start"));
    unmount();
    render(<QueryClientProvider client={client}><AssistantPanel compact /></QueryClientProvider>);
    fireEvent.click(btn("Emergency stop"));
    await screen.findByText("stopped");
    await expand();
    await act(async () => { finishStart({ ...s, state: "speaking" }); });
    expect(client.getQueryData<AssistantSnapshot>(["assistant"])?.state).toBe("stopped");
    expect(screen.getByText("stopped")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Speak" })).toBeNull();
  });

  it("sends manual text without assisted approval", async () => {
    const { posts } = mount(fixture("manual", "listening"));
    await expand();
    fireEvent.change(screen.getByRole("textbox", { name: "Text to speak" }), { target: { value: "Hello" } });
    fireEvent.click(btn("Speak"));
    await waitFor(() => expect(posts).toEqual([{ action: "speak", text: "Hello", approved: false }]));
  });

  it("preserves the next manual reply typed while the previous Speak is pending", async () => {
    const s = fixture("manual", "listening");
    let finishSpeak!: (result: AssistantSnapshot) => void;
    const { posts } = mount(s, () => new Promise<AssistantSnapshot>((resolve) => { finishSpeak = resolve; }));
    await expand();
    const reply = screen.getByRole<HTMLTextAreaElement>("textbox", { name: "Text to speak" });
    fireEvent.change(reply, { target: { value: "First reply" } });
    fireEvent.click(btn("Speak"));
    await waitFor(() => expect(posts).toEqual([{ action: "speak", text: "First reply", approved: false }]));
    fireEvent.change(reply, { target: { value: "Second reply" } });
    await act(async () => { finishSpeak(s); });
    expect(reply.value).toBe("Second reply");
    expect(btn("Speak").disabled).toBe(false);
    expect(posts).toHaveLength(1);
  });

  it("keeps unsaved settings during polling, sends tokens once, and clears the inputs", async () => {
    const s = fixture("copilot", "idle");
    const { posts } = mount(s, (request) => ({ ...s, configuration: request.configuration! }));
    await expand();
    fireEvent.click(screen.getByText("Local services and audio routing"));
    const url = screen.getByLabelText<HTMLInputElement>("VoiceStudio URL (loopback)");
    const token = screen.getByLabelText<HTMLInputElement>("Speech token (optional)");
    fireEvent.change(url, { target: { value: "http://localhost:3901" } });
    fireEvent.change(token, { target: { value: "synthetic-test-value" } });
    await waitFor(() => expect(vi.mocked(fetch).mock.calls.filter(([, init]) => init?.method === "GET").length).toBeGreaterThan(1));
    expect(url.value).toBe("http://localhost:3901");
    fireEvent.click(btn("Discover providers"));
    await waitFor(() => expect(posts).toHaveLength(1));
    expect(posts[0]).toMatchObject({ speechToken: "synthetic-test-value", configuration: { speechURL: url.value } });
    expect(posts[0]).not.toHaveProperty("llmToken");
    expect(token.value).toBe("");
    fireEvent.click(btn("Discover providers"));
    await waitFor(() => expect(posts).toHaveLength(2));
    expect(posts[1]).not.toHaveProperty("speechToken");
  });
});
